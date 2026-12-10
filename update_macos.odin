#+build darwin
package native_update

import "core:fmt"
import "core:os"
import "core:strings"
import "base:intrinsics"
import "core:sys/posix"
import "core:time"

foreign import libc "system:c"
foreign libc {
	renamex_np :: proc(old_path, new_path: cstring, flags: u32) -> i32 ---
}

RENAME_SWAP :: 2
COMMAND_TIMEOUT :: 60 * time.Second
DOWNLOAD_TIMEOUT :: 5 * time.Minute

// run starts a fixed system executable with separate arguments, never a shell,
// and reaps it on timeout or when cancel becomes true.
run :: proc(arguments: []string, cancel: ^bool, timeout := COMMAND_TIMEOUT) -> bool {
	if cancel != nil && intrinsics.atomic_load(cancel) {return false}
	child, start_error := os.process_start({command = arguments})
	if start_error != nil {return false}
	started := time.tick_now()
	for {
		state, wait_error := os.process_wait(child, 100 * time.Millisecond)
		if wait_error == nil {return state.exited && state.success && state.exit_code == 0}
		if wait_error != .Timeout || (cancel != nil && intrinsics.atomic_load(cancel)) || time.tick_since(started) >= timeout {
			_ = os.process_kill(child)
			_, _ = os.process_wait(child)
			return false
		}
	}
}

temporary_directory :: proc(parent: string) -> string {
	trimmed := strings.trim_right(parent, "/")
	if trimmed == "" {trimmed = "/"}
	template := strings.clone_to_cstring(fmt.tprintf("%s/.native-update-XXXXXX", trimmed), context.temp_allocator)
	if posix.mkdtemp(cast([^]u8)template) == nil {return ""}
	return strings.clone(string(template))
}

@(private="file")
path_is_symlink :: proc(path: string) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {return false}
	return posix.S_ISLNK(st.st_mode)
}

// requirement is the code requirement a bundle must satisfy: this team's
// Developer ID, this bundle ID and exactly the announced version.
requirement :: proc(config: Config, version: string) -> (string, bool) {
	_, version_ok := version_parse(version)
	if !version_ok || !identifier_valid(config.bundle_id, "") || !identifier_valid(config.team_id, "") {return "", false}
	return fmt.tprintf(
		`=anchor apple generic and certificate leaf[subject.OU] = "%s" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and identifier "%s" and info[CFBundleShortVersionString] = "%s"`,
		config.team_id, config.bundle_id, version,
	), true
}

bundle_verify :: proc(config: Config, path, version: string, cancel: ^bool) -> bool {
	text, ok := requirement(config, version)
	return ok && run({"/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", text, path}, cancel)
}

download :: proc(url, output: string, file: File, cancel: ^bool) -> bool {
	arguments := []string{
		"/usr/bin/curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https",
		"--connect-timeout", "15", "--max-time", "300",
		"--max-filesize", fmt.tprintf("%d", file.bytes), "--output", output, url,
	}
	return run(arguments, cancel, DOWNLOAD_TIMEOUT) && file_verify(output, file)
}

feed_directory :: proc(feed_url: string) -> (string, bool) {
	if !strings.has_prefix(feed_url, "https://") {return "", false}
	for b in transmute([]u8)feed_url {
		if b <= 0x20 || b == 0x7f {return "", false}
	}
	slash := strings.last_index_byte(feed_url, '/')
	if slash <= len("https://") {return "", false}
	return feed_url[:slash], true
}

// prepare checks the feed and, when it announces a newer version, downloads,
// unpacks and verifies it into a staging directory. On `.Error` or `.Up_To_Date`
// any temporary staging directory is cleaned up before returning. Only `.Ready`
// owns a staging directory and heap allocations (release with `discard`).
prepare :: proc(config: Config, current_version: string, cancel: ^bool = nil) -> Prepared {
	directory, feed_ok := feed_directory(config.feed_url)
	if !feed_ok || !bundle_name_valid(config.bundle_name) {return {status = .Error, error = "update feed is not configured"}}
	temporary, temporary_error := os.temp_dir(context.temp_allocator)
	if temporary_error != nil {return {status = .Error, error = "no temporary directory"}}
	root := temporary_directory(temporary)
	if root == "" {return {status = .Error, error = "could not create the staging directory"}}
	keep_root := false
	defer if !keep_root {
		os.remove_all(root)
		delete(root)
	}
	manifest_path := fmt.tprintf("%s/update.json", root)
	manifest_limit := File{bytes = MAX_MANIFEST_BYTES}
	arguments := []string{
		"/usr/bin/curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https",
		"--connect-timeout", "15", "--max-time", "30",
		"--max-filesize", fmt.tprintf("%d", manifest_limit.bytes), "--output", manifest_path, config.feed_url,
	}
	if !run(arguments, cancel, 30 * time.Second) {
		return {status = .Error, error = "update check failed"}
	}
	if manifest_handle, open_error := os.open(manifest_path); open_error != nil {
		return {status = .Error, error = "update metadata could not be read"}
	} else {
		manifest_size, size_error := os.file_size(manifest_handle)
		os.close(manifest_handle)
		if size_error != nil || manifest_size <= 0 || manifest_size > MAX_MANIFEST_BYTES {
			return {status = .Error, error = "update metadata is invalid"}
		}
	}
	data, read_error := os.read_entire_file(manifest_path, context.temp_allocator)
	if read_error != nil {
		return {status = .Error, error = "update metadata could not be read"}
	}
	manifest, valid := manifest_decode(data, config.bundle_id)
	if !valid {
		return {status = .Error, error = "update metadata is invalid"}
	}
	if !version_newer(manifest.version, current_version) {
		manifest_destroy(&manifest)
		return {status = .Up_To_Date}
	}
	archive := fmt.tprintf("%s/download.zip", root)
	unpacked := fmt.tprintf("%s/staged", root)
	app := fmt.tprintf("%s/%s", unpacked, config.bundle_name)
	if !download(fmt.tprintf("%s/%s", directory, manifest.archive.name), archive, manifest.archive, cancel) {
		manifest_destroy(&manifest)
		return {status = .Error, error = "update download failed verification"}
	}
	if !run({"/usr/bin/ditto", "-x", "-k", archive, unpacked}, cancel) || path_is_symlink(app) || !bundle_verify(config, app, manifest.version, cancel) {
		manifest_destroy(&manifest)
		return {status = .Error, error = "update bundle failed verification"}
	}
	keep_root = true
	return Prepared{
		status = .Ready,
		manifest = manifest,
		root = root,
		app_path = strings.clone(app),
	}
}

// discard removes a staging directory and releases owned allocations.
discard :: proc(prepared: ^Prepared) {
	if prepared == nil {return}
	if prepared.root != "" {
		os.remove_all(prepared.root)
		delete(prepared.root)
	}
	if prepared.app_path != "" {
		delete(prepared.app_path)
	}
	manifest_destroy(&prepared.manifest)
	prepared^ = {}
}

// apply replaces the installed bundle (or bare executable) with the verified one:
// it copies beside the installed path (same volume), verifies the copy again and
// swaps the two with renamex_np, so the installed copy is never half-written. It
// returns an error message, or "" once the new copy is in place; the previous one
// is removed.
apply :: proc(config: Config, prepared: ^Prepared, installed_app: string) -> string {
	if prepared == nil || prepared.status != .Ready {return "no verified update is ready"}
	if !bundle_name_valid(config.bundle_name) {return "invalid installed application path"}
	slash := strings.last_index_byte(installed_app, '/')
	if slash <= 0 || installed_app[slash+1:] != config.bundle_name {return "invalid installed application path"}
	root := temporary_directory(installed_app[:slash])
	if root == "" {return "cannot write beside the installed app"}
	defer {
		os.remove_all(root)
		delete(root)
	}
	candidate := fmt.tprintf("%s/%s", root, config.bundle_name)
	if !run({"/usr/bin/ditto", prepared.app_path, candidate}, nil) || !bundle_verify(config, candidate, prepared.manifest.version, nil) {
		return "could not prepare the verified app for installation"
	}
	if renamex_np(strings.clone_to_cstring(installed_app, context.temp_allocator), strings.clone_to_cstring(candidate, context.temp_allocator), RENAME_SWAP) != 0 {
		return "could not replace the app; the installed version was left unchanged"
	}
	return ""
}

// Copyright 2026 Forkop contributors
// Licensed to the public under the GPL-2.0-or-later.

import * as fs from 'fs';

const JOB_ROOT = '/tmp/forkop-backup-ui';
const PREFIX = JOB_ROOT + '/job.';
const JOB_COMMAND = '/bin/sh /usr/libexec/forkop-backup-ui ';
const MAX_FILE = 8 * 1024 * 1024;
// Use the installed generation even if the previous package's bytecode
// cache is still within its short validation window.
const BACKUP_COMMAND = 'FORKOP_LIB=/usr/lib/forkop /usr/bin/forkop config_backup_';

function failure(reason) {
	return { ok: false, status: 'rejected', reason };
}

function reply(value, status) {
	if (status)
		http.status(status, 'Backup request failed');
	http.prepare_content('application/json');
	http.write(sprintf('%J', value));
}

function quote(value) {
	return "'" + replace(value, /'/g, "'\\''") + "'";
}

function read_result(path) {
	try {
		let data = fs.readfile(path, 4096);
		let result = data ? json(data) : null;
		if (type(result?.ok) == 'bool')
			return result;
	} catch (e) {}
	return failure('operation_failed');
}

function remove_job(dir) {
	fs.unlink(dir + '/archive');
	if (fs.lstat(dir + '/archive'))
		return;
	for (let name in ['owner', 'ready', 'deadline', 'deadline.next', 'lease'])
		fs.unlink(dir + '/' + name);
	fs.rmdir(dir);
}

function run_job_command(operation, dir) {
	let status = system(JOB_COMMAND + operation + ' ' + quote(dir) + ' >/dev/null 2>&1');
	return status > 255 ? status >> 8 : status;
}

function private_job_root() {
	let stat = fs.lstat(JOB_ROOT);
	if (!stat) {
		fs.mkdir(JOB_ROOT, 0700);
		stat = fs.lstat(JOB_ROOT);
	}
	return stat?.type == 'directory' && stat.uid == 0 && (stat.mode & 0777) == 0700;
}

function new_job(owner) {
	if (!private_job_root())
		return null;
	let id = replace(trim(fs.readfile('/proc/sys/kernel/random/uuid') || ''), '-', '');
	let dir = PREFIX + id;
	if (!match(id, /^[a-f0-9]{32}$/) || !fs.mkdir(dir, 0700))
		return null;
	if (fs.writefile(dir + '/owner', owner, 0600) != length(owner) ||
	    run_job_command('prepare', dir) != 0) {
		remove_job(dir);
		return null;
	}
	return dir;
}

function expired(dir) {
	let deadline = trim(fs.readfile(dir + '/deadline', 32) || '');
	let uptime = match(fs.readfile('/proc/uptime', 64) || '', /^([0-9]+)\./);
	return !match(deadline, /^[0-9]+$/) || !uptime || int(uptime[1]) >= int(deadline);
}

function owned_job(owner, id) {
	if (type(id) != 'string' || !match(id, /^[a-f0-9]{32}$/) || !private_job_root())
		return null;
	let dir = PREFIX + id;
	if (fs.lstat(dir)?.type != 'directory' || !fs.lstat(dir + '/lease') ||
	    fs.readfile(dir + '/owner', 64) != owner)
		return null;
	if (fs.lstat(dir + '/started') && !fs.lstat(dir + '/result'))
		return dir;
	return expired(dir) ? null : dir;
}

function run_backup(dir, command) {
	let pipe = fs.popen(BACKUP_COMMAND + command + ' ' + quote(dir + '/archive') + ' 2>/dev/null', 'r');
	if (!pipe)
		return failure('operation_failed');
	let data = pipe.read(4096);
	let status = pipe.close();
	try {
		let value = json(data || '');
		if (type(value?.ok) == 'bool' && value.ok == (status == 0))
			return value;
	} catch (e) {}
	return failure('operation_failed');
}

function export_backup(owner) {
	let dir = new_job(owner);
	if (!dir)
		return reply(failure('staging_failed'));
	let stream;
	try {
		let result = run_backup(dir, 'export');
		if (!result.ok)
			reply(result);
		else if (!(stream = fs.open(dir + '/archive', 'r')))
			reply(failure('output_unavailable'));
		else {
			http.header('Content-Disposition', 'attachment; filename="forkop-config.forkop-backup"');
			http.header('Content-Length', '' + fs.stat(dir + '/archive').size);
			http.prepare_content('application/octet-stream');
			while (true) {
				let data = stream.read(16384);
				if (!length(data))
					break;
				http.write(data);
			}
		}
	} catch (e) {}
	if (stream)
		stream.close();
	remove_job(dir);
}

function inspect_backup(dir) {
	let size = http.getenv('CONTENT_LENGTH') || '';
	if (http.getenv('CONTENT_TYPE') != 'application/octet-stream' ||
	    !match(size, /^[1-9][0-9]{0,7}$/) || int(size) > MAX_FILE)
		return reply(failure('invalid_upload'), 400);

	let file = fs.open(dir + '/archive', 'wx', 0600);
	if (!file)
		return reply(failure('invalid_upload'), 400);

	let result = failure('invalid_upload');
	try {
		let received = 0, ended = false;
		http.setfilehandler((meta, chunk, eof) => {
			if (eof) {
				ended = true;
				return;
			}
			received += length(chunk);
			if (received > int(size) || file.write(chunk) != length(chunk))
				die('Could not stage backup');
		});
		http.content();
		file.close();
		file = null;
		if (ended && received == int(size) && fs.stat(dir + '/archive')?.size == received)
			result = run_backup(dir, 'inspect');
	} catch (e) {}
	if (file)
		file.close();
	if (result.ok) {
		if (expired(dir))
			result = failure('job_unavailable');
		else if (fs.writefile(dir + '/ready', '1', 0600) != 1)
			result = failure('staging_failed');
	}
	if (!result.ok)
		remove_job(dir);
	else
		result.job = substr(dir, length(PREFIX));
	reply(result);
}

function job_command_result(dir, status) {
	if (status == 66)
		return failure('job_unavailable');
	if (status == 75) {
		if (fs.lstat(dir + '/result'))
			return read_result(dir + '/result');
		if (fs.lstat(dir + '/started'))
			return { ok: true, status: 'running' };
	}
	return failure('operation_failed');
}

function start_import(dir, owner) {
	let edits = ubus.call('uci', 'changes', { config: 'forkop', ubus_rpc_session: owner });
	if (length(edits?.changes))
		return failure('uncommitted_configuration');
	// A browser disconnect or uhttpd's request deadline must not stop apply
	// or rollback. The detached worker holds the job lease while applying it.
	let status = run_job_command('start', dir);
	return status == 0 ? { ok: true, status: 'running' } : job_command_result(dir, status);
}

function authorized_owner() {
	http.header('Cache-Control', 'no-store');
	http.header('X-Content-Type-Options', 'nosniff');
	if (http.getenv('REQUEST_METHOD') != 'POST') {
		http.header('Allow', 'POST');
		reply(failure('method_not_allowed'), 405);
		return null;
	}
	let owner = ctx?.authsession;
	if (dispatched?.readonly !== false || type(owner) != 'string' || !match(owner, /^[a-f0-9]{32}$/)) {
		reply(failure('permission_required'), 403);
		return null;
	}
	return owner;
}

function action() {
	let owner = authorized_owner();
	if (!owner)
		return;
	let operation = http.formvalue('operation');
	if (operation == 'export')
		return export_backup(owner);
	if (operation == 'prepare') {
		let dir = new_job(owner);
		return reply(dir ? { ok: true, status: 'waiting_upload', job: substr(dir, length(PREFIX)) } :
		    failure('staging_failed'));
	}

	let dir = owned_job(owner, http.formvalue('job'));
	if (!dir)
		return reply(failure('job_unavailable'), 404);
	if (fs.lstat(dir + '/result'))
		return reply(read_result(dir + '/result'));
	if (fs.lstat(dir + '/started'))
		return reply({ ok: true, status: 'running' });
	if (operation == 'status')
		return reply({ ok: true, status: fs.lstat(dir + '/ready') ? 'valid' : 'waiting_upload' });
	if (operation == 'cancel') {
		let status = run_job_command('cancel', dir);
		return reply(status == 0 ? { ok: true, status: 'cancelled' } : job_command_result(dir, status));
	}
	if (operation == 'import')
		return reply(fs.lstat(dir + '/ready') ? start_import(dir, owner) : failure('invalid_upload'));
	reply(failure('invalid_operation'), 400);
}

function upload() {
	let owner = authorized_owner();
	if (!owner)
		return;
	// LuCI parses the body to check a form token. Require a one-shot,
	// session-bound ID obtained from the CSRF-protected prepare request so
	// the archive can instead be streamed directly to its private file.
	let dir = owned_job(owner, http.formvalue('job', true));
	if (!dir || fs.lstat(dir + '/started') || fs.lstat(dir + '/ready'))
		return reply(failure('job_unavailable'), 404);
	inspect_backup(dir);
}

return { action, upload };

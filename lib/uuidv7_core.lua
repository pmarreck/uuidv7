-- LuaJIT UUIDv7 core with the project's nanosecond layout.
-- Shared by the CLI (locked-file counter backends) and the daemon (in-memory backend).
-- Pure LuaJIT + FFI, zero dependencies.

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
	typedef long long int64_t;
	typedef int int32_t;
	struct timeval { long tv_sec; long tv_usec; };
	struct timespec { long tv_sec; long tv_nsec; };
	int gettimeofday(struct timeval *tv, void *tz);
	int clock_gettime(int clk_id, struct timespec *tp);
	int getrandom(void *buf, size_t buflen, unsigned int flags);
	int getentropy(void *buf, size_t buflen);
	typedef int mode_t;
	typedef long off_t;
	typedef long ssize_t;
	int open(const char *pathname, int flags, ...);
	int close(int fd);
	ssize_t read(int fd, void *buf, size_t count);
	ssize_t write(int fd, const void *buf, size_t count);
	int unlink(const char *pathname);
	off_t lseek(int fd, off_t offset, int whence);
	int ftruncate(int fd, off_t length);
	int flock(int fd, int operation);
	int mkdir(const char *pathname, mode_t mode);
	long long strtoll(const char *nptr, char **endptr, int base);
	static const int LOCK_EX = 2;
	static const int LOCK_UN = 8;
	static const int SEEK_SET = 0;
	static const int CLOCK_REALTIME = 0;
]]

local C = ffi.C
-- open(2) flags differ by platform; O_RDWR is 2 on both.
local O_RDWR, O_CREAT = 0x0002, (jit.os == "OSX") and 0x0200 or 0x0040
-- O_NOFOLLOW: a symlink planted at the state path is refused, never written through.
local O_NOFOLLOW = (jit.os == "OSX") and 0x0100 or ((jit.arch == "arm64" or jit.arch == "arm") and 0x8000 or 0x20000)
local M = {}

M.VERSION = "0.2.0"

local is_macos = jit.os == "OSX"
local is_windows = jit.os == "Windows"
M.is_windows = is_windows

if is_windows then
	ffi.cdef[[
		typedef struct { uint32_t dwLowDateTime; uint32_t dwHighDateTime; } uuidv7_FILETIME;
		void GetSystemTimePreciseAsFileTime(uuidv7_FILETIME *ft);
		int32_t BCryptGenRandom(void *alg, uint8_t *buf, uint32_t len, uint32_t flags);
		typedef struct { uintptr_t Internal; uintptr_t InternalHigh; uint32_t Offset; uint32_t OffsetHigh; void *hEvent; } uuidv7_OVERLAPPED;
		void *CreateFileA(const char *name, uint32_t access, uint32_t share, void *sa, uint32_t disposition, uint32_t flags, void *tmpl);
		int LockFileEx(void *h, uint32_t flags, uint32_t reserved, uint32_t lo, uint32_t hi, uuidv7_OVERLAPPED *ov);
		int UnlockFileEx(void *h, uint32_t reserved, uint32_t lo, uint32_t hi, uuidv7_OVERLAPPED *ov);
		int ReadFile(void *h, void *buf, uint32_t n, uint32_t *got, void *ov);
		int WriteFile(void *h, const void *buf, uint32_t n, uint32_t *put, void *ov);
		uint32_t SetFilePointer(void *h, int32_t dist, int32_t *dist_hi, uint32_t method);
		int SetEndOfFile(void *h);
		int CloseHandle(void *h);
		long long _strtoi64(const char *nptr, char **endptr, int base);
	]]
end
-- msvcrt.dll has no strtoll; _strtoi64 has the same saturating semantics.
local strtoll = is_windows and C._strtoi64 or C.strtoll

-- Windows FILETIME (100 ns ticks since 1601-01-01 UTC) to Unix epoch nanoseconds.
local FILETIME_UNIX_EPOCH = 116444736000000000LL
local function filetime_to_unix_ns(ft)
	return (ffi.cast("int64_t", ft) - FILETIME_UNIX_EPOCH) * 100LL
end
M.filetime_to_unix_ns = filetime_to_unix_ns

-- Current time in nanoseconds since epoch (true ns on Linux and macOS >= 10.12).
local function get_nanotime()
	if is_windows then
		-- 100 ns resolution; ordering below that comes from the counter.
		local ft = ffi.new("uuidv7_FILETIME")
		C.GetSystemTimePreciseAsFileTime(ft)
		return filetime_to_unix_ns(bit.bor(bit.lshift(ffi.cast("uint64_t", ft.dwHighDateTime), 32), ft.dwLowDateTime))
	end
	local ts = ffi.new("struct timespec")
	if C.clock_gettime(C.CLOCK_REALTIME, ts) == 0 then
		return ffi.cast("int64_t", ts.tv_sec) * 1000000000LL + ffi.cast("int64_t", ts.tv_nsec)
	end
	local tv = ffi.new("struct timeval")
	if C.gettimeofday(tv, nil) == 0 then
		return ffi.cast("int64_t", tv.tv_sec) * 1000000000LL + ffi.cast("int64_t", tv.tv_usec) * 1000LL
	end
	return ffi.cast("int64_t", os.time()) * 1000000000LL
end
M.get_nanotime = get_nanotime

-- Cryptographically secure random bytes (getrandom/getentropy//dev/urandom),
-- with a loud, mute-able fallback to non-secure math.random.
local function get_random_bytes(count)
	local buf = ffi.new("uint8_t[?]", count)
	if is_windows then
		local BCRYPT_USE_SYSTEM_PREFERRED_RNG = 2
		local ok, good = pcall(function()
			return ffi.load("bcrypt").BCryptGenRandom(nil, buf, count, BCRYPT_USE_SYSTEM_PREFERRED_RNG) == 0
		end)
		if ok and good then return buf end
	elseif not is_macos then
		local ok = pcall(function() return C.getrandom(buf, count, 0) == count end)
		if ok then return buf end
	end
	if count <= 256 then
		local ok = pcall(function() return C.getentropy(buf, count) == 0 end)
		if ok then return buf end
	end
	local f = io.open("/dev/urandom", "rb")
	if f then
		local data = f:read(count)
		f:close()
		if data and #data == count then ffi.copy(buf, data, count); return buf end
	end
	if not os.getenv("UUIDV7_SILENCE_INSECURE_RANDOM") then
		io.stderr:write("\27[31muuidv7 WARNING: no secure RNG available (getrandom/getentropy//dev/urandom all failed); " ..
			"falling back to math.random, which is NOT cryptographically secure. " ..
			"Set UUIDV7_SILENCE_INSECURE_RANDOM=1 to mute this warning.\27[0m\n")
	end
	math.randomseed(tonumber(get_nanotime()))
	for i = 0, count - 1 do buf[i] = math.random(0, 255) end
	return buf
end
M.get_random_bytes = get_random_bytes

local COUNTER_MASK = bit.lshift(1ULL, 54) - 1ULL
local COUNTER_INIT_MASK = bit.rshift(COUNTER_MASK, 1)
local NS_PER_MS = 1000000LL

local function num_to_dec(v) return (tostring(v):gsub("[uUlL]+$", "")) end

-- Parse an explicit epoch-nanosecond timestamp. Returns int64 for decimal input in
-- [0, INT64_MAX]; nil, "timestamp out of range" for other decimal integers (UUIDv7
-- cannot encode pre-epoch time, and saturating an overflow would mint a wrong
-- time); nil alone when the string is not a decimal integer at all.
local INT64_MAX_DEC = "9223372036854775807"
local function parse_static(s)
	if type(s) ~= "string" or not s:match("^%-?%d+$") then return nil end
	local neg, digits = s:match("^(%-?)0*(%d-)$")
	if digits == "" then return 0LL end
	if neg == "-" or #digits > #INT64_MAX_DEC or (#digits == #INT64_MAX_DEC and digits > INT64_MAX_DEC) then
		return nil, "timestamp out of range"
	end
	return strtoll(digits, nil, 10)
end
M.parse_static = parse_static

-- Milliseconds (int64) to nanoseconds, refusing values whose product overflows int64.
local MAX_MS = 9223372036854LL
function M.ms_to_ns(ms)
	if ms < 0LL or ms > MAX_MS then return nil, "timestamp out of range" end
	return ms * NS_PER_MS
end

-- 64 big-endian bits from the OS CSPRNG; the default counter-seed source.
local function os_random_u64()
	local b = get_random_bytes(8)
	local v = 0ULL
	for i = 0, 7 do v = bit.bor(bit.lshift(v, 8), ffi.cast("uint64_t", b[i])) end
	return v
end
M.os_random_u64 = os_random_u64

local function random_counter_init(random_u64)
	return bit.band(ffi.cast("uint64_t", (random_u64 or os_random_u64)()), COUNTER_INIT_MASK)
end

-- Pure state transition. Returns (effective_nanotime:int64, counter:uint64, kind:string).
-- kind in {"new","same_ns","rollback","ts_ahead"} for stats.
-- random_u64 (optional) supplies counter seeds; it defaults to the OS CSPRNG and is
-- injectable so tests and the differential oracle can fix the seed sequence.
local function advance(stored_nt, stored_ctr, current_nt, is_static, random_u64)
	if is_static then
		if stored_nt ~= nil and stored_nt == current_nt then
			local ctr = bit.band(stored_ctr + 1ULL, COUNTER_MASK)
			if ctr == 0ULL then ctr = random_counter_init(random_u64) end
			return current_nt, ctr, "same_ns"
		end
		return current_nt, random_counter_init(random_u64), "new"
	end
	if stored_nt == nil or current_nt > stored_nt then
		return current_nt, random_counter_init(random_u64), "new"
	end
	local kind = (current_nt == stored_nt) and "same_ns" or "rollback"
	local eff = stored_nt
	local ctr = bit.band(stored_ctr + 1ULL, COUNTER_MASK)
	if ctr == 0ULL then
		eff = stored_nt + 1LL
		ctr = random_counter_init(random_u64)
		kind = "ts_ahead"
	end
	return eff, ctr, kind
end
M.advance = advance

-- ===== Counter backends =====

-- In-memory (daemon single-process): fastest, no I/O, strictly monotonic.
local MemoryCounter = {}
MemoryCounter.__index = MemoryCounter
function MemoryCounter:new() return setmetatable({ _nt = nil, _ctr = nil }, self) end
function MemoryCounter:get_next(current_nt, is_static, random_u64)
	local eff, ctr, kind = advance(self._nt, self._ctr, current_nt, is_static, random_u64)
	self._nt, self._ctr = eff, ctr
	return eff, ctr, kind
end

-- ===== per-user state directory =====
-- The counter file and the daemon socket live in one per-user directory, never
-- found through TMPDIR, HOME or XDG_* (those differ between shells, Nix dev
-- shells, cron and services, which would split the counter). On Linux and macOS
-- it is /tmp/uuidv7-<uid>-<uuidv7> (RAM-backed where /tmp is tmpfs or a RAM disk):
-- /tmp is shared, so the name is unguessable, remembered in a private directory of
-- the user's, and replaced when another user takes it. On Windows it is
-- <Local AppData>\Temp\uuidv7. UUIDV7_STATE_DIR overrides it (tests, deliberate
-- isolation). On POSIX the directory is used only when it is a real directory
-- owned by the effective user with no group or other access.
-- (context: docs/plan_context/counter_scope.md)
if is_windows then
	ffi.cdef[[
		int SHGetFolderPathA(void *hwnd, int csidl, void *token, uint32_t flags, char *path);
		int CreateDirectoryA(const char *path, void *sa);
	]]
else
	ffi.cdef[[
		uint32_t geteuid(void);
		int fstat(int fd, void *buf);
		int lstat(const char *path, void *buf);
		int fchmod(int fd, mode_t mode);
		int fchmodat(int dirfd, const char *path, mode_t mode, int flags);
		int fstatat(int dirfd, const char *path, void *buf, int flags);
		int openat(int dirfd, const char *pathname, int flags, ...);
		int renameat(int olddirfd, const char *oldpath, int newdirfd, const char *newpath);
	]]
	if is_macos then
		ffi.cdef[[
			struct passwd { char *pw_name; char *pw_passwd; uint32_t pw_uid; uint32_t pw_gid; long pw_change;
				char *pw_class; char *pw_gecos; char *pw_dir; char *pw_shell; long pw_expire; };
		]]
	else
		ffi.cdef[[
			struct passwd { char *pw_name; char *pw_passwd; uint32_t pw_uid; uint32_t pw_gid;
				char *pw_gecos; char *pw_dir; char *pw_shell; };
		]]
	end
	ffi.cdef[[ struct passwd *getpwuid(uint32_t uid); ]]
end
local CSIDL_LOCAL_APPDATA = 0x1c
local STATE_DIR_MODE = 448   -- 0700
local O_DIRECTORY = is_macos and 0x100000 or ((jit.arch == "arm64" or jit.arch == "arm") and 0x4000 or 0x10000)
local DIR_FLAGS = bit.bor(O_DIRECTORY, O_NOFOLLOW)
local AT_SYMLINK_NOFOLLOW = is_macos and 0x20 or 0x100
local ENOENT, EACCES = 2, 13
-- struct stat field offsets: st_mode (width), st_uid.
local ST_MODE_OFF, ST_MODE_U16, ST_UID_OFF
if is_macos then ST_MODE_OFF, ST_MODE_U16, ST_UID_OFF = 4, true, 16
elseif jit.arch == "arm64" then ST_MODE_OFF, ST_MODE_U16, ST_UID_OFF = 16, false, 24
else ST_MODE_OFF, ST_MODE_U16, ST_UID_OFF = 24, false, 28 end
local S_IFMT, S_IFDIR, S_IFREG, S_IFSOCK = 0xF000, 0x4000, 0x8000, 0xC000

local function stat_mode(st)
	return ST_MODE_U16 and ffi.cast("uint16_t*", st + ST_MODE_OFF)[0] or ffi.cast("uint32_t*", st + ST_MODE_OFF)[0]
end

local function stat_uid(st)
	return ffi.cast("uint32_t*", st + ST_UID_OFF)[0]
end

local function owned_dir(st)
	return bit.band(stat_mode(st), S_IFMT) == S_IFDIR and stat_uid(st) == C.geteuid()
end

-- Create the directory and any missing parents (0700 on POSIX; Windows
-- directories inherit the per-user Local AppData ACL). Existing ones are kept.
function M.ensure_dir(dir)
	local prefix = ""
	for part, sep in dir:gmatch("([^/\\]*)([/\\]?)") do
		prefix = prefix .. part
		if part ~= "" and not part:match("^%a:$") then
			if is_windows then C.CreateDirectoryA(prefix, nil) else C.mkdir(prefix, STATE_DIR_MODE) end
		end
		prefix = prefix .. sep
		if sep == "" then break end
	end
end

-- Recover a directory whose owner bits prevent a readable open.
local function open_inaccessible_dir(dir, st)
	if jit.os == "Linux" then
		local O_PATH, AT_EMPTY_PATH = 0x200000, 0x1000
		local fd = C.open(dir, bit.bor(DIR_FLAGS, O_PATH))
		if fd < 0 then return -1 end
		local opened = -1
		if C.fstat(fd, st) == 0 and owned_dir(st) and C.fchmodat(fd, "", STATE_DIR_MODE, AT_EMPTY_PATH) == 0 then
			opened = C.openat(fd, ".", O_DIRECTORY)
		end
		C.close(fd)
		return opened
	end
	if not is_macos then return -1 end
	-- macOS needs a pathname to repair mode 0000. Pin a parent whose entries
	-- other users cannot replace (including a sticky /tmp).
	local parent_path, leaf = dir:match("^(.*)/([^/]+)$")
	if not parent_path then parent_path, leaf = ".", dir
	elseif parent_path == "" then parent_path = "/" end
	local parent = C.open(parent_path, O_DIRECTORY)
	if parent < 0 then return -1 end
	local opened = -1
	if C.fstat(parent, st) == 0 and (stat_uid(st) == 0 or stat_uid(st) == C.geteuid())
		and (bit.band(stat_mode(st), 18) == 0 or bit.band(stat_mode(st), 512) ~= 0)
		and C.fstatat(parent, leaf, st, AT_SYMLINK_NOFOLLOW) == 0 and owned_dir(st)
		and C.fchmodat(parent, leaf, STATE_DIR_MODE, AT_SYMLINK_NOFOLLOW) == 0 then
		opened = C.openat(parent, leaf, DIR_FLAGS)
	end
	C.close(parent)
	return opened
end

-- Open a real directory owned by the effective user and restore mode 0700.
-- The fd anchors mode repairs and subsequent openat() calls. Caller closes it.
function M.open_private_dir(dir)
	local fd = C.open(dir, DIR_FLAGS)
	if fd < 0 and ffi.errno() == ENOENT then
		M.ensure_dir(dir)
		fd = C.open(dir, DIR_FLAGS)
	end
	local st = ffi.new("uint8_t[256]")
	if fd < 0 and ffi.errno() == EACCES then fd = open_inaccessible_dir(dir, st) end
	if fd < 0 then return nil end
	if C.fstat(fd, st) == 0 and owned_dir(st)
		and (bit.band(stat_mode(st), 0xFFF) == STATE_DIR_MODE or C.fchmod(fd, STATE_DIR_MODE) == 0) then return fd end
	C.close(fd)
	return nil
end

-- Verify an existing entry independently of the directory's current mode.
-- O_NONBLOCK lets us reject FIFOs without waiting on them. Retry transient
-- macOS ENOENT when creating a file concurrently.
local CREATE_ATTEMPTS = 4
local O_NONBLOCK = is_macos and 0x0004 or 0x800
local CREATE_RW = bit.bor(O_CREAT, O_RDWR)
local function open_state_file(dfd, name, flags)
	local fd = -1
	for _ = 1, CREATE_ATTEMPTS do
		fd = C.openat(dfd, name, bit.bor(flags, O_NOFOLLOW, O_NONBLOCK), ffi.new("int", 384))   -- 0600
		if fd >= 0 or bit.band(flags, O_CREAT) == 0 or ffi.errno() ~= ENOENT then break end
	end
	if fd < 0 then return -1 end
	local st = ffi.new("uint8_t[256]")
	if C.fstat(fd, st) == 0 then
		local links = is_macos and ffi.cast("uint16_t*", st + 6)[0]
			or (jit.arch == "arm64" and ffi.cast("uint32_t*", st + 20)[0] or ffi.cast("uint64_t*", st + 16)[0])
		local mode = stat_mode(st)
		if bit.band(mode, S_IFMT) == S_IFREG and stat_uid(st) == C.geteuid() and links == 1
			and bit.band(mode, 18) == 0 then return fd end
	end
	C.close(fd)
	return -1
end

-- ----- the remembered state directory name (Linux, macOS) -----
local POINTER, POINTER_TMP, POINTER_LOCK = "state-dir", "state-dir.tmp", "state-dir.lock"
local O_WRONLY = 0x0001

-- Where the state directory's name is remembered: UUIDV7_STATE_HOME, else
-- ~/.local/state/uuidv7 with ~ from the account database (getpwuid), not $HOME.
local function state_home()
	local o = os.getenv("UUIDV7_STATE_HOME")
	if o and o ~= "" then return (o:gsub("/+$", "")) end
	local pw = C.getpwuid(C.geteuid())
	if pw == nil or pw.pw_dir == nil then return nil end
	return ffi.string(pw.pw_dir):gsub("/+$", "") .. "/.local/state/uuidv7"
end

-- The remembered name, if it is exactly /tmp/uuidv7-<uid>-<32 lowercase hex>.
local function read_pointer(hfd, uid)
	local fd = open_state_file(hfd, POINTER, 0)
	if fd < 0 then return nil end
	local buf = ffi.new("char[128]")
	local n = C.read(fd, buf, 128)
	C.close(fd)
	if n <= 0 then return nil end
	return ffi.string(buf, n):match("^(/tmp/uuidv7%-" .. uid .. "%-" .. ("[0-9a-f]"):rep(32) .. ")\n?$")
end

-- Whether `path` is this user's directory: "ours" (created if missing, as after a
-- reboot), or "taken" when something else is there: another user's directory, a
-- symlink or a file. Permissions are left to open_private_dir.
local function claim_dir(path)
	local st = ffi.new("uint8_t[256]")
	local rc = C.lstat(path, st)
	if rc < 0 and ffi.errno() == ENOENT then
		C.mkdir(path, STATE_DIR_MODE)
		rc = C.lstat(path, st)
	end
	return rc == 0 and owned_dir(st) and "ours" or "taken"
end

-- Remember `path` atomically: write a temporary file, then rename it into place.
local function write_pointer(hfd, path)
	local fd = open_state_file(hfd, POINTER_TMP, bit.bor(O_CREAT, O_WRONLY))
	if fd < 0 then return false end
	local text = path .. "\n"
	local ok = C.ftruncate(fd, 0) == 0 and C.write(fd, text, #text) == #text
	C.close(fd)
	return ok and C.renameat(hfd, POINTER_TMP, hfd, POINTER) == 0
end

-- The unguessable state directory /tmp/uuidv7-<uid>-<uuidv7>, remembered in
-- state_home(). A new name is chosen, under flock and re-checked after locking so
-- concurrent first calls agree, when none is remembered or another user has taken
-- the remembered one. The UUIDv7 comes from an in-memory counter: only its random
-- bits matter here. Returns the path, or nil and why.
local function remembered_state_dir()
	local uid = tostring(C.geteuid())
	local home = state_home()
	if not home then return nil, "no home directory to remember the counter state directory in (set UUIDV7_STATE_DIR)" end
	local hfd = M.open_private_dir(home)
	if not hfd then
		return nil, "cannot use " .. home .. " to remember the counter state directory " ..
			"(it must be a private directory owned by this user, with no symlinks)"
	end
	local dir = read_pointer(hfd, uid)
	if dir and claim_dir(dir) == "ours" then C.close(hfd); return dir end
	local lfd = open_state_file(hfd, POINTER_LOCK, CREATE_RW)
	if lfd < 0 then C.close(hfd); return nil, "cannot lock " .. home .. "/" .. POINTER_LOCK end
	C.flock(lfd, C.LOCK_EX)
	dir = read_pointer(hfd, uid)
	if not (dir and claim_dir(dir) == "ours") then
		dir = nil
		for _ = 1, CREATE_ATTEMPTS do
			local name = "/tmp/uuidv7-" .. uid .. "-" .. M.format_uuid((M.generate_bytes(MemoryCounter:new())), false)
			if C.mkdir(name, STATE_DIR_MODE) == 0 then
				if write_pointer(hfd, name) then dir = name end
				break
			end
		end
	end
	C.flock(lfd, C.LOCK_UN)
	C.close(lfd)
	C.close(hfd)
	if not dir then return nil, "cannot choose a counter state directory in /tmp (remembered in " .. home .. ")" end
	return dir
end

-- The state directory path, or nil and why when none can be found.
function M.state_dir()
	local o = os.getenv("UUIDV7_STATE_DIR")
	if o and o ~= "" then return (o:gsub("[/\\]+$", "")) end
	if is_windows then
		local buf = ffi.new("char[260]")
		local ok, rc = pcall(function() return ffi.load("shell32").SHGetFolderPathA(nil, CSIDL_LOCAL_APPDATA, nil, 0, buf) end)
		if not ok or rc ~= 0 then return nil, "no Local AppData folder found (set UUIDV7_STATE_DIR)" end
		return ffi.string(buf) .. "\\Temp\\uuidv7"
	end
	return remembered_state_dir()
end

-- Path of a file in the state directory, or nil.
function M.state_file(name)
	local dir = M.state_dir()
	return dir and (dir .. "/" .. name)
end

-- Verify an existing per-user socket independently of the directory's mode.
function M.user_socket_path()
	local dir = M.state_dir()
	if not dir then return "" end
	if not is_windows then
		local dfd = M.open_private_dir(dir)
		if not dfd then return "" end
		local st = ffi.new("uint8_t[256]")
		local rc = C.fstatat(dfd, "uuidv7.sock", st, AT_SYMLINK_NOFOLLOW)
		local usable = rc == 0 and bit.band(stat_mode(st), S_IFMT) == S_IFSOCK and stat_uid(st) == C.geteuid()
			or (rc < 0 and ffi.errno() == ENOENT)
		C.close(dfd)
		if not usable then return "" end
	end
	return dir .. "/uuidv7.sock"
end

-- Small text files in the private state directory (for example the system
-- service refusal count). Read returns nil when absent or unreadable; write
-- reports success. Both refuse a state directory that is not private.
function M.read_state_text(name)
	local dir = M.state_dir()
	if not dir then return nil end
	if is_windows then
		local f = io.open(dir .. "\\" .. name, "rb"); if not f then return nil end
		local t = f:read("*a"); f:close(); return t
	end
	local dfd = M.open_private_dir(dir)
	if not dfd then return nil end
	local fd = open_state_file(dfd, name, 0)
	C.close(dfd)
	if fd < 0 then return nil end
	local buf = ffi.new("char[64]")
	local n = C.read(fd, buf, 64)
	C.close(fd)
	return n >= 0 and ffi.string(buf, n) or nil
end
function M.write_state_text(name, text)
	local dir = M.state_dir()
	if not dir then return false end
	if is_windows then
		M.ensure_dir(dir)
		local f = io.open(dir .. "\\" .. name, "wb"); if not f then return false end
		f:write(text); f:close(); return true
	end
	local dfd = M.open_private_dir(dir)
	if not dfd then return false end
	local fd = open_state_file(dfd, name, CREATE_RW)
	C.close(dfd)
	if fd < 0 then return false end
	C.ftruncate(fd, 0)
	local w = C.write(fd, text, #text)
	C.close(fd)
	return w == #text
end

-- ===== system service socket =====
-- An installed system service listens at a fixed path in a directory only an
-- administrator can create: /run/uuidv7 (Linux), /var/run/uuidv7 (macOS),
-- %ProgramData%\uuidv7 (Windows). UUIDV7_SYSTEM_SOCK overrides the path.
local SYSTEM_SOCK_DEFAULT = is_macos and "/var/run/uuidv7/uuidv7.sock" or "/run/uuidv7/uuidv7.sock"
local CSIDL_COMMON_APPDATA = 0x23
if is_windows then
	ffi.cdef[[
		uint32_t GetFileAttributesA(const char *path);
		uint32_t GetNamedSecurityInfoA(const char *name, int type, uint32_t info, void **owner, void **group, void **dacl, void **sacl, void **sd);
		int IsWellKnownSid(void *sid, int type);
		int EqualSid(void *a, void *b);
		void *LocalFree(void *mem);
		void *GetCurrentProcess(void);
		int OpenProcessToken(void *process, uint32_t access, void **token);
		int GetTokenInformation(void *token, int cls, void *info, uint32_t len, uint32_t *ret);
	]]
else
	ffi.cdef[[ int access(const char *path, int mode); ]]
end

function M.system_socket_path()
	local o = os.getenv("UUIDV7_SYSTEM_SOCK")
	if o and o ~= "" then return o end
	if is_windows then
		local buf = ffi.new("char[260]")
		local ok, rc = pcall(function() return ffi.load("shell32").SHGetFolderPathA(nil, CSIDL_COMMON_APPDATA, nil, 0, buf) end)
		if not ok or rc ~= 0 then return nil end
		return ffi.string(buf) .. "\\uuidv7\\uuidv7.sock"
	end
	return SYSTEM_SOCK_DEFAULT
end

function M.path_exists(path)
	if is_windows then return C.GetFileAttributesA(path) ~= 0xFFFFFFFF end
	return C.access(path, 0) == 0
end

-- Windows: is `path` owned by LocalSystem, LocalService, NetworkService,
-- Administrators or the current user? (GetNamedSecurityInfo owner SID.)
local function win_trusted_owner(path)
	local advapi = ffi.load("advapi32")
	local owner, sd = ffi.new("void*[1]"), ffi.new("void*[1]")
	local SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION = 1, 1
	if advapi.GetNamedSecurityInfoA(path, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION, owner, nil, nil, nil, sd) ~= 0 then
		return false
	end
	local trusted = false
	for _, wk in ipairs({ 22, 23, 24, 26 }) do   -- WinLocalSystem/LocalService/NetworkService/BuiltinAdministrators
		if advapi.IsWellKnownSid(owner[0], wk) ~= 0 then trusted = true end
	end
	if not trusted then
		local tok = ffi.new("void*[1]")
		if advapi.OpenProcessToken(C.GetCurrentProcess(), 8, tok) ~= 0 then   -- TOKEN_QUERY
			local info, got = ffi.new("uint8_t[256]"), ffi.new("uint32_t[1]")
			if advapi.GetTokenInformation(tok[0], 1, info, 256, got) ~= 0 then   -- TokenUser
				trusted = advapi.EqualSid(owner[0], ffi.cast("void**", info)[0]) ~= 0
			end
			C.CloseHandle(tok[0])
		end
	end
	C.LocalFree(sd[0])
	return trusted
end

-- Whether a system socket at `path` can only have been placed by an
-- administrator, the service or this user. POSIX: its directory is a real
-- directory (not a symlink) owned by root or this user that group and other
-- cannot write. Windows: the directory and the socket file are owned by a
-- system account, Administrators or this user. Returns ok, reason.
function M.trusted_socket(path)
	local dir = path:match("^(.*)[/\\][^/\\]+$") or "."
	if is_windows then
		if not win_trusted_owner(dir) then return false, "its directory " .. dir .. " is not owned by an administrator, a system account or this user" end
		if not win_trusted_owner(path) then return false, "it is not owned by an administrator, a system account or this user" end
		return true
	end
	local fd = C.open(dir, bit.bor(O_DIRECTORY, O_NOFOLLOW), ffi.new("int", 0))
	if fd < 0 then return false, "its directory " .. dir .. " is not a real directory" end
	local st = ffi.new("uint8_t[256]")
	local ok = false
	if C.fstat(fd, st) == 0 then
		local mode = ST_MODE_U16 and ffi.cast("uint16_t*", st + ST_MODE_OFF)[0] or ffi.cast("uint32_t*", st + ST_MODE_OFF)[0]
		local uid = ffi.cast("uint32_t*", st + ST_UID_OFF)[0]
		ok = bit.band(mode, S_IFMT) == S_IFDIR and (uid == 0 or uid == C.geteuid()) and bit.band(mode, 18) == 0   -- 022
	end
	C.close(fd)
	if not ok then return false, "its directory " .. dir .. " is not owned by root or this user, or group or other can write it" end
	return true
end

-- Why a counter cannot use its state file (no state directory, one that is not
-- private or is a symlink, or a symlinked sequence file). A UUID from a counter
-- of the process's own would not be ordered with other processes' UUIDs, so none
-- is generated: ordering is the promise. uuidv7z prints the same text.
function M.unusable_state_error(dir, why)
	why = dir and ("cannot use the counter state in " .. dir ..
		" (it must be a private directory owned by this user, with no symlinks)")
		or why or "no counter state directory found (set UUIDV7_STATE_DIR)"
	return why .. "; no UUID generated, since it would not be ordered with other processes' UUIDs"
end

-- Tell an optional `on_unusable(message)` hook (the daemon's) when the state file
-- becomes unusable: once per switch, not per request.
local function note_state(self, usable)
	if usable then self._unusable = false; return end
	if self._unusable then return end
	self._unusable = true
	if self.on_unusable then self.on_unusable(M.unusable_state_error(self.dir, self.dir_why)) end
end

-- Filesystem (Linux and macOS CLI default): flock'd file in the state directory, atomic cross-process RMW.
local FsCounter = {}
FsCounter.__index = FsCounter
function FsCounter:new()
	local dir, why = M.state_dir()
	return setmetatable({ dir = dir, dir_why = why }, self)
end
-- Parse the "ns:counter" state text into (int64, uint64), or nil for empty/garbled.
local function parse_state(s)
	local s_nt, s_ctr = s:match("(%-?%d+):(%d+)")
	if not (s_nt and s_ctr) then return nil end
	return strtoll(s_nt, nil, 10), ffi.cast("uint64_t", strtoll(s_ctr, nil, 10))
end

-- Run fn(mem) under the file lock, where mem is a MemoryCounter seeded from the
-- stored state; the state mem ends in is written back once before unlocking. One
-- locked read-modify-write then covers a whole batch. Without a usable file, fn
-- does not run and the result is nil, reason.
function FsCounter:locked(fn)
	local fd = -1
	local dfd = self.dir and M.open_private_dir(self.dir)
	if dfd then
		fd = open_state_file(dfd, "sequence", CREATE_RW)
		C.close(dfd)
	end
	local mem = MemoryCounter:new()
	note_state(self, fd >= 0)
	if fd < 0 then return nil, M.unusable_state_error(self.dir, self.dir_why) end
	C.flock(fd, C.LOCK_EX)
	C.lseek(fd, 0, C.SEEK_SET)
	local buf = ffi.new("char[?]", 96)
	local n = C.read(fd, buf, 95)
	if n > 0 then mem._nt, mem._ctr = parse_state(ffi.string(buf, n)) end
	local r = { fn(mem) }
	if mem._nt ~= nil then
		local out = num_to_dec(mem._nt) .. ":" .. num_to_dec(mem._ctr)
		C.lseek(fd, 0, C.SEEK_SET)
		C.ftruncate(fd, 0)
		C.write(fd, out, #out)
	end
	C.flock(fd, C.LOCK_UN)
	C.close(fd)
	return unpack(r)
end
-- Windows: a LockFileEx-locked state file, same "ns:counter" text format as FsCounter.
local WinCounter = {}
WinCounter.__index = WinCounter
function WinCounter:new()
	local dir, why = M.state_dir()
	return setmetatable({ dir = dir, dir_why = why, filepath = dir and (dir .. "/sequence") }, self)
end
function WinCounter:locked(fn)
	local GENERIC_RW, SHARE_RW, OPEN_ALWAYS, LOCKFILE_EXCLUSIVE = 0xC0000000, 3, 4, 2
	-- FILE_ATTRIBUTE_TEMPORARY asks the cache manager to keep the file in memory.
	local FILE_ATTRIBUTE_TEMPORARY = 0x100
	local function open_file()
		local r = C.CreateFileA(self.filepath, GENERIC_RW, SHARE_RW, nil, OPEN_ALWAYS, FILE_ATTRIBUTE_TEMPORARY, nil)
		if ffi.cast("intptr_t", r) == -1 then return nil end
		return r
	end
	local h = nil
	if self.filepath then
		h = open_file()
		if not h then M.ensure_dir(M.state_dir()); h = open_file() end
	end
	local mem = MemoryCounter:new()
	note_state(self, h ~= nil)
	if h == nil then return nil, M.unusable_state_error(self.dir, self.dir_why) end
	local ov = ffi.new("uuidv7_OVERLAPPED")
	C.LockFileEx(h, LOCKFILE_EXCLUSIVE, 0, 0xFFFFFFFF, 0xFFFFFFFF, ov)
	local buf = ffi.new("char[?]", 96)
	local got = ffi.new("uint32_t[1]")
	C.SetFilePointer(h, 0, nil, 0)
	if C.ReadFile(h, buf, 95, got, nil) ~= 0 and got[0] > 0 then
		mem._nt, mem._ctr = parse_state(ffi.string(buf, got[0]))
	end
	local r = { fn(mem) }
	if mem._nt ~= nil then
		local out = num_to_dec(mem._nt) .. ":" .. num_to_dec(mem._ctr)
		C.SetFilePointer(h, 0, nil, 0)
		C.WriteFile(h, out, #out, got, nil)
		C.SetEndOfFile(h)
	end
	C.UnlockFileEx(h, 0, 0xFFFFFFFF, 0xFFFFFFFF, ov)
	C.CloseHandle(h)
	return unpack(r)
end

-- File-backed counters: one value is a batch of one.
local function locked_get_next(self, current_nt, is_static, random_u64)
	return self:locked(function(mem) return mem:get_next(current_nt, is_static, random_u64) end)
end
FsCounter.get_next, WinCounter.get_next = locked_get_next, locked_get_next
MemoryCounter.locked = function(self, fn) return fn(self) end
function M.new_counter(backend)
	if backend == "auto" or backend == nil then
		backend = is_windows and "win" or "fs"
	end
	if backend == "win" then return WinCounter:new() end
	if backend == "memory" then return MemoryCounter:new()
	elseif backend == "fs" then return FsCounter:new()
	end
	error("uuidv7_core: unknown counter backend " .. tostring(backend))
end

-- Project UUIDv7 layout: 16 bytes (1-indexed table) from an effective epoch
-- nanosecond and a 54-bit counter. 48-bit unix_ts_ms, version 7, the 20-bit
-- sub-millisecond nanosecond split across rand_a (12) and rand_b (8), variant 10,
-- then the counter in the low 54 bits of rand_b.
local function encode_bytes(eff, ctr)
	local ms = ffi.cast("uint64_t", eff / NS_PER_MS)
	local ns = tonumber(eff % NS_PER_MS)
	local ns_hi12 = bit.band(bit.rshift(ns, 8), 0xFFF)
	local ns_lo8 = bit.band(ns, 0xFF)
	local rand_b = bit.bor(bit.lshift(ffi.cast("uint64_t", ns_lo8), 54), bit.band(ctr, COUNTER_MASK))
	local u = {}
	u[1] = tonumber(bit.band(bit.rshift(ms, 40), 0xFF))
	u[2] = tonumber(bit.band(bit.rshift(ms, 32), 0xFF))
	u[3] = tonumber(bit.band(bit.rshift(ms, 24), 0xFF))
	u[4] = tonumber(bit.band(bit.rshift(ms, 16), 0xFF))
	u[5] = tonumber(bit.band(bit.rshift(ms, 8), 0xFF))
	u[6] = tonumber(bit.band(ms, 0xFF))
	u[7] = bit.bor(0x70, bit.rshift(ns_hi12, 8))
	u[8] = bit.band(ns_hi12, 0xFF)
	u[9]  = tonumber(bit.bor(0x80, bit.band(bit.rshift(rand_b, 56), 0x3F)))
	u[10] = tonumber(bit.band(bit.rshift(rand_b, 48), 0xFF))
	u[11] = tonumber(bit.band(bit.rshift(rand_b, 40), 0xFF))
	u[12] = tonumber(bit.band(bit.rshift(rand_b, 32), 0xFF))
	u[13] = tonumber(bit.band(bit.rshift(rand_b, 24), 0xFF))
	u[14] = tonumber(bit.band(bit.rshift(rand_b, 16), 0xFF))
	u[15] = tonumber(bit.band(bit.rshift(rand_b, 8), 0xFF))
	u[16] = tonumber(bit.band(rand_b, 0xFF))
	return u
end
M.encode_bytes = encode_bytes

-- Build the 16 UUID bytes for one value. Returns (bytes, kind), or nil, reason.
local function generate_bytes(counter, static_nanotime, clock, random_u64)
	local is_static = static_nanotime ~= nil
	local current = static_nanotime or (clock or get_nanotime)()
	local eff, ctr, kind = counter:get_next(current, is_static, random_u64)
	if eff == nil then return nil, ctr end   -- unusable state file: ctr is the reason
	return encode_bytes(eff, ctr), kind
end
M.generate_bytes = generate_bytes

-- A generator with injectable clock (returns int64 epoch ns), counter-seed source
-- and counter backend. Defaults match the CLI; injection exists for deterministic
-- coarse-clock and differential tests.
local Generator = {}
Generator.__index = Generator
function M.new_generator(opts)
	opts = opts or {}
	return setmetatable({
		clock = opts.clock or get_nanotime,
		random_u64 = opts.random_u64,
		counter = opts.counter or M.new_counter("auto"),
	}, Generator)
end
function Generator:next_bytes(static_nanotime)
	return generate_bytes(self.counter, static_nanotime, self.clock, self.random_u64)
end

local function format_uuid(b, with_hyphens)
	local hex = {}
	for i = 1, 16 do hex[i] = string.format("%02x", b[i]) end
	if with_hyphens then
		return table.concat(hex, "", 1, 4) .. "-" .. table.concat(hex, "", 5, 6) .. "-" ..
		       table.concat(hex, "", 7, 8) .. "-" .. table.concat(hex, "", 9, 10) .. "-" ..
		       table.concat(hex, "", 11, 16)
	end
	return table.concat(hex)
end
M.format_uuid = format_uuid

-- Recover the original epoch timestamp encoded in a UUIDv7 produced by this tool.
-- The inverse of generate_bytes' time encoding. `unit` is "ms" (the 48-bit
-- unix_ts_ms field) or "ns" (full epoch nanoseconds, including the sub-ms bits we
-- pack into rand_a/rand_b). The counter and any randomization live in bits the
-- timestamp does not occupy, so this is exact regardless of counter increments.
-- Accepts the UUID with or without hyphens, in any capitalization.
-- Returns a decimal string, or nil plus an error message on malformed input.
local function extract_timestamp(uuid, unit)
	unit = unit or "ms"
	if unit ~= "ms" and unit ~= "ns" then return nil, "unit must be 'ms' or 'ns'" end
	if type(uuid) ~= "string" then return nil, "uuid must be a string" end
	local hex = uuid:gsub("%-", ""):lower()
	if #hex ~= 32 or hex:match("[^0-9a-f]") then
		return nil, "expected 32 hex digits (with or without hyphens), got: " .. uuid
	end
	local b = {}
	for i = 0, 15 do b[i + 1] = tonumber(hex:sub(i * 2 + 1, i * 2 + 2), 16) end
	-- bytes 1-6: unix_ts_ms, big-endian 48-bit.
	local ms = 0ULL
	for i = 1, 6 do ms = bit.bor(bit.lshift(ms, 8), ffi.cast("uint64_t", b[i])) end
	if unit == "ms" then return num_to_dec(ms) end
	-- Reassemble the 20-bit sub-ms nanosecond: hi12 = byte7 low nibble + byte8;
	-- lo8 = top 6 bits of byte9 (after the variant) + top 2 bits of byte10.
	local ns_hi12 = bit.bor(bit.lshift(bit.band(b[7], 0x0F), 8), b[8])
	local ns_lo8  = bit.bor(bit.lshift(bit.band(b[9], 0x3F), 2), bit.rshift(b[10], 6))
	local ns_in_ms = bit.bor(bit.lshift(ns_hi12, 8), ns_lo8)
	-- ms*1e6 + ns_in_ms can exceed 2^64 (max 48-bit ms), so build the decimal
	-- exactly: ns_in_ms (20 bits) may carry one into the millisecond digits.
	local carry, rem = math.floor(ns_in_ms / 1000000), ns_in_ms % 1000000
	local ms_c = ms + ffi.cast("uint64_t", carry)
	if ms_c == 0ULL then return tostring(rem) end
	return num_to_dec(ms_c) .. string.format("%06d", rem)
end
M.extract_timestamp = extract_timestamp

-- High-level: generate `count` formatted UUID strings. Returns (lines, kind_counts),
-- or nil, reason when the counter's state file is unusable.
-- opts = { time=int64|nil, hyphens=bool, count=int }
function M.generate(counter, opts)
	opts = opts or {}
	local count = opts.count or 1
	local lines = {}
	local kinds = { new = 0, same_ns = 0, rollback = 0, ts_ahead = 0 }
	local done, why = counter:locked(function(c)
		for i = 1, count do
			local b, kind = generate_bytes(c, opts.time)
			lines[i] = format_uuid(b, opts.hyphens)
			kinds[kind] = (kinds[kind] or 0) + 1
		end
		return true
	end)
	if not done then return nil, why end
	return lines, kinds
end

return M

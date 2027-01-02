local fs = require "nixio.fs"
local sys = require "luci.sys"
local util = require "luci.util"

local M = {}
local tail_available = sys.call("command -v tail >/dev/null 2>&1") == 0

local mojibake_markers = {
	string.char(233, 150, 186, 63),
	string.char(233, 151, 129, 63),
	string.char(230, 191, 160, 63),
	string.char(230, 191, 158, 63),
	string.char(230, 191, 161, 63),
	string.char(233, 151, 130, 63),
	string.char(233, 150, 187, 63),
	string.char(231, 188, 130, 63),
	string.char(233, 150, 184, 63),
	string.char(231, 128, 185, 63),
	string.char(229, 169, 181, 63),
	string.char(233, 144, 160, 63),
	string.char(231, 188, 129, 63)
}

local function iconv_available()
	return sys.call("command -v iconv >/dev/null 2>&1") == 0
end

local function run_iconv_command(cmd)
	if not iconv_available() then
		return nil
	end

	local repaired = sys.exec(cmd)
	if repaired and repaired ~= "" then
		return repaired
	end

	return nil
end

local function tr(text)
	if type(translate) == "function" then
		return translate(text)
	end
	return text
end

local log_message_exact_map = {
	["start failed: missing executable vnt2_cli"] = "Start failed: missing executable vnt2_cli",
	["start failed: runtime toml export failed"] = "Start failed: runtime config export failed",
	["client disabled; runtime toml export failed"] = "Client disabled; runtime config export failed, keeping the previous runtime config",
	["export skipped: client config missing network_code and subscription"] = "Export skipped: client config is missing network_code and subscription",
	["client enabled but not configured; start skipped"] = "Client enabled but not configured (network_code/subscription missing); start skipped",
	["export failed: client config missing network_code and subscription"] = "Export failed: client config is missing network_code and subscription",
	["export failed: tunnel_addr and tunnel_port are mutually exclusive"] = "Export failed: tunnel_addr and tunnel_port are mutually exclusive",
	["export failed: unable to publish runtime toml"] = "Export failed: unable to write the runtime config file",
	["control tool vnt2_ctrl is missing or invalid; status page will show control info as unavailable"] = "Control tool vnt2_ctrl is missing or invalid; control info on the status page will be unavailable",
	["service start flow begin"] = "Service start flow begin",
	["vnt2_cli config section not found"] = "vnt2_cli config section not found",
	["start_service finished"] = "Service start flow finished",
	["service stop flow begin"] = "Service stop flow begin",
	["service stopped"] = "Service stopped",
	["bundle missing vnt2_cli"] = "Bundle is missing vnt2_cli",
	["bundle binaries are not valid ELF files"] = "Bundle binaries are not valid ELF files",
	["install bundle to /usr/bin failed"] = "Failed to install the bundle to /usr/bin",
}

local log_message_pattern_rules = {
	{ "^starting (.+) with config (.+)$", "Starting %1 with config %2" },
	{ "^runtime toml exported: (.+)$", "Runtime config exported: %1" },
	{ "^using (.+) ctrl=(.+) port=(.+) conf=(.+)$", "Using %1 control tool %2 control port %3 config %4" },
	{ "^checking (.+) releases list: (.+)$", "Checking the %1 release list: %2" },
	{ "^checking release endpoint: (.+)$", "Checking the release endpoint: %1" },
	{ "^checking releases list: (.+)$", "Checking the release list: %1" },
	{ "^failed to create install directory (.+)$", "Failed to create the install directory: %1" },
	{ "^failed to copy binary to (.+) from (.+)$", "Failed to copy the binary: target=%1 source=%2" },
	{ "^failed to chmod binary (.+)$", "Failed to set the executable permission: %1" },
	{ "^binary not found after install (.+)$", "Binary not found after install: %1" },
	{ "^mirror (.+) not supported for repo (.+), fallback to (.+)$", "Mirror %1 is not supported for repo %2; falling back to %3" },
	{ "^mirror strategy (.+) not supported for repo (.+), fallback to github$", "Mirror strategy %1 is not supported for repo %2; falling back to GitHub" },
	{ "^cached bundle found, reuse (.+)$", "Found a cached bundle; reusing directory: %1" },
	{ "^query target release repo=(.+) tag=(.+) arch=(.+) scope=(.+)$", "Preparing to query the release: repo=%1 tag=%2 arch=%3 scope=%4" },
	{ "^querying (.+) release repo=(.+) tag=(.+) mirror=(.+) strategy=(.+) arch=(.+)$", "Querying the %1 release: repo=%2 tag=%3 mirror=%4 strategy=%5 arch=%6" },
	{ "^release query failed repo=(.+) tag=(.+) mirror=(.+)$", "Release query failed: repo=%1 tag=%2 mirror=%3" },
	{ "^release query ok: (.+)$", "Release query succeeded: %1" },
	{ "^no release asset matched arch=(.+) scope=(.+) mirror=(.+)$", "No matching release asset found: arch=%1 scope=%2 mirror=%3" },
	{ "^selected asset (.+) mirror=(.+)$", "Selected release asset: %1 mirror=%2" },
	{ "^selected asset (.+)$", "Selected release asset: %1" },
	{ "^reusing downloaded asset (.+)$", "Reusing the downloaded asset: %1" },
	{ "^cached asset invalid, remove and redownload (.+)$", "Cached asset is invalid; removed it and downloading again: %1" },
	{ "^asset download started tool=(.+) timeout=(.+) mirror=(.+) file=(.+)$", "Started downloading the asset: tool=%1 timeout=%2 mirror=%3 file=%4" },
	{ "^asset download failed tool=(.+) rc=(.+) received=(.+) mirror=(.+) used_url=(.+)$", "Asset download failed: tool=%1 rc=%2 received=%3 mirror=%4 url=%5" },
	{ "^asset download ok tool=(.+) used_url=(.+) mirror=(.+) file=(.+)$", "Asset download completed: tool=%1 url=%2 mirror=%3 file=%4" },
	{ "^asset download failed tool=(.+) mirror=(.+) url=(.+)$", "Asset download failed: tool=%1 mirror=%2 url=%3" },
	{ "^asset download failed tool=(.+) url=(.+)$", "Asset download failed: tool=%1 url=%2" },
	{ "^downloaded release asset invalid or corrupted scope=(.+) file=(.+) size=(.+) mirror=(.+)$", "Downloaded asset is invalid or corrupted: scope=%1 file=%2 size=%3 mirror=%4" },
	{ "^downloaded asset invalid or corrupted (.+)$", "Downloaded asset is invalid or corrupted: %1" },
	{ "^extract failed, remove cache and switch mirror (.+)$", "Extraction failed; removed the cache and switched mirror: %1" },
	{ "^extract failed, remove cache and retry (.+)$", "Extraction failed; removed the cache and retrying: %1" },
	{ "^retry asset download failed tool=(.+) mirror=(.+) url=(.+)$", "Retry asset download failed: tool=%1 mirror=%2 url=%3" },
	{ "^retry asset download failed tool=(.+) url=(.+)$", "Retry asset download failed: tool=%1 url=%2" },
	{ "^retried asset still invalid (.+)$", "Asset is still invalid after retry: %1" },
	{ "^extract asset failed (.+)$", "Failed to extract the asset: %1" },
	{ "^bundle missing vnt2_cli mirror=(.+)$", "Bundle is missing vnt2_cli: mirror=%1" },
	{ "^bundle missing vnt2_ctrl mirror=(.+)$", "Bundle is missing vnt2_ctrl: mirror=%1" },
	{ "^bundle binaries are not valid ELF files mirror=(.+)$", "Bundle binaries are not valid ELF files: mirror=%1" },
	{ "^bundle installed: cli=(.+) ctrl=(.+) mirror=(.+) url=(.+)$", "Binaries installed: cli=%1 ctrl=%2 mirror=%3 url=%4" },
	{ "^upload rejected: archive does not contain vnt2_cli$", "Upload rejected: the archive does not contain vnt2_cli" },
	{ "^upload failed: extracted vnt2_cli is not a valid ELF binary$", "Upload failed: the extracted vnt2_cli is not a valid ELF binary" },
	{ "^upload note: archive has no vnt2_ctrl; kept existing control tool$", "Upload note: the archive has no vnt2_ctrl; keeping the existing control tool" },
	{ "^upload warning: extracted vnt2_ctrl is not a valid ELF binary; kept existing control tool$", "Upload warning: the extracted vnt2_ctrl is not a valid ELF binary; keeping the existing control tool" },
	{ "^all download mirrors failed repo=(.+) tag=(.+) strategy=(.+) arch=(.+) scope=(.+)$", "All download mirrors failed: repo=%1 tag=%2 strategy=%3 arch=%4 scope=%5" },
	{ "^(.+) auto download failed, fallback to uploaded binary (.+)$", "%1 auto download failed; falling back to the uploaded binary: %2" },

	-- Binary (vnt2_cli) runtime/startup error hints: map the binary's own error
	-- wording to the responsible plugin setting so the merged runtime log and the
	-- status page "last start error" field explain *which* option is wrong.
	{ "IP重复", "Registration failed: this virtual IP is used by another device or an old session on the same network (the server has not released the old lease). This is not a local setting error; restart the peer or wait for the server to reclaim it." },
	{ "[Ii]P重复", "Registration failed: this virtual IP is used by another device or an old session on the same network (the server has not released the old lease)." },
	{ "invalid[^%c]*ip", "Invalid virtual IP format: check Device and NIC -> Fixed Virtual IP (use a valid CIDR such as 10.26.0.x/24)." },
	{ "invalid[^%c]*config", "Runtime config parse failed: the config text most likely contains invalid TOML; refill it from the settings form." },
	{ "failed to parse", "Runtime config parse failed: the config text most likely contains invalid TOML; refill it from the settings form." },
	{ "toml parse error", "Runtime config parse failed: TOML syntax error; check the config editor text." },
	{ "permission denied", "Permission denied: make sure vnt2_cli runs as root and /tmp/logs is writable." },
	{ "no such file", "File missing: the binary or config file path does not exist." },
	{ "address already in use", "Control port is in use: check Basic Settings -> Control Port (ctrl_port, default 11233) and make sure no other program uses it." },
	{ "addr in use", "Control port is in use: check the ctrl_port setting (default 11233)." },
	{ "panic", "The binary crashed (panic): see the captured stderr below; usually the binary is incompatible with this firmware or CPU." },
	{ "invalid[^%c]*token", "Invalid network token: check Basic Settings -> Network Code / Subscription URL." },
	{ "invalid[^%c]*subscription", "Invalid subscription: check Basic Settings -> Subscription URL." },
	{ "invalid[^%c]*network_code", "Invalid network code: check Basic Settings -> Network Code." },
	{ "invalid[^%c]*server", "Invalid server address: check the addresses in Basic Settings -> Server Address." },
}

function M.sanitize_text(content)
	content = tostring(content or "")
	content = content:gsub("\27%[[%d;?]*[%a]", "")
	content = content:gsub("\27%][^\7]*\7", "")
	content = content:gsub("%z", "")
	content = content:gsub("\r", "")
	return content
end

function M.translate_log_message(message)
	message = tostring(message or "")
	if message == "" then
		return message
	end

	if log_message_exact_map[message] then
		return tr(log_message_exact_map[message])
	end

	for _, rule in ipairs(log_message_pattern_rules) do
		local translated, count = message:gsub(rule[1], tr(rule[2]))
		if count > 0 then
			return translated
		end
	end

	return message
end

function M.translate_log_text(content)
	content = tostring(content or "")
	if content == "" then
		return content
	end

	local has_trailing_newline = content:sub(-1) == "\n"
	local lines = {}

	for line in (content .. "\n"):gmatch("(.-)\n") do
		local prefix, message = line:match("^(.- : )(.*)$")
		if prefix then
			lines[#lines + 1] = prefix .. M.translate_log_message(message)
		else
			lines[#lines + 1] = M.translate_log_message(line)
		end
	end

	local translated = table.concat(lines, "\n")
	if not has_trailing_newline and translated:sub(-1) == "\n" then
		translated = translated:sub(1, -2)
	end
	return translated
end

function M.looks_like_mojibake(content)
	content = tostring(content or "")
	if content == "" then
		return false
	end

	for _, marker in ipairs(mojibake_markers) do
		if content:find(marker, 1, true) then
			return true
		end
	end

	return false
end

function M.repair_mojibake_text(content)
	content = tostring(content or "")
	if content == "" or not M.looks_like_mojibake(content) then
		return content
	end

	local repaired = run_iconv_command(string.format(
		"printf '%%s' %s | iconv -f UTF-8 -t GB18030 2>/dev/null",
		util.shellquote(content)
	))
	return repaired or content
end

function M.read_text_file(path)
	local content = path and path ~= "" and fs.access(path) and (fs.readfile(path) or "") or ""
	if content ~= "" and path and path ~= "" and M.looks_like_mojibake(content) then
		local repaired = run_iconv_command(string.format(
			"iconv -f UTF-8 -t GB18030 %s 2>/dev/null",
			util.shellquote(path)
		))
		if repaired then
			content = repaired
		end
	end

	return M.sanitize_text(content)
end

function M.normalize_text(content)
	return M.sanitize_text(M.repair_mojibake_text(content))
end

function M.normalize_log_text(content)
	return M.translate_log_text(M.normalize_text(content))
end

local function keep_last_lines(content, max_lines)
	content = tostring(content or "")
	max_lines = tonumber(max_lines or 0) or 0
	if max_lines <= 0 or content == "" then
		return content
	end

	local has_trailing_newline = content:sub(-1) == "\n"
	local lines = {}
	for line in (content .. "\n"):gmatch("(.-)\n") do
		lines[#lines + 1] = line
	end

	if has_trailing_newline and lines[#lines] == "" then
		table.remove(lines, #lines)
	end

	if #lines <= max_lines then
		return table.concat(lines, "\n") .. (has_trailing_newline and #lines > 0 and "\n" or "")
	end

	local start_idx = #lines - max_lines + 1
	local out = {}
	for i = start_idx, #lines do
		out[#out + 1] = lines[i]
	end

	return table.concat(out, "\n") .. (has_trailing_newline and #out > 0 and "\n" or "")
end

function M.read_log_file(path, max_lines)
	local limit = tonumber(max_lines or 0) or 0
	if limit <= 0 then
		return M.normalize_log_text(M.read_text_file(path))
	end

	local content = ""
	if path and path ~= "" and fs.access(path) then
		if tail_available then
			content = sys.exec(string.format("tail -n %d %s 2>/dev/null", limit, util.shellquote(path))) or ""
		end
		if content == "" then
			content = keep_last_lines(M.read_text_file(path), limit)
			return M.normalize_log_text(content)
		end
	end

	return M.normalize_log_text(content)
end

-- The merged log blends two sources with different timestamp styles:
--   * LuCI/plugin logs: "2026-10-05 22:31:39 config : ..." (local time, space separator)
--   * Rust client logs: "2026-10-05T14:31:47.033195971+00:00 ..." (UTC, T separator)
-- The old matcher only recognised the space form, so every client line fell
-- back to an empty timestamp and was sorted to the very front of the merged
-- output - making the timeline look scrambled. We now parse both into a real
-- epoch (seconds) so the merge is chronologically correct regardless of the
-- device timezone.
local TZ_OFFSET = (function()
	local t = os.time()
	return os.difftime(t, os.time(os.date("!*t", t)))
end)()

-- Convert a "YYYY-MM-DD HH:MM:SS" token emitted by the Rust client (UTC) into
-- the device local timezone. Plugin/shell logs are already local, so only the
-- client sources (vnt2.log, cli-stderr) should pass through this.
local LOG_TS_PAT = "(%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d)"
local function utc_to_local_ts(s)
	local y, mo, d, h, mi, se = tostring(s):match("^(%d+)%-(%d+)%-(%d+) (%d+):(%d+):(%d+)$")
	if not y then return s end
	local epoch = os.time({
		year = tonumber(y), month = tonumber(mo), day = tonumber(d),
		hour = tonumber(h), min = tonumber(mi), sec = tonumber(se), isdst = false
	})
	if not epoch then return s end
	return os.date("%Y-%m-%d %H:%M:%S", epoch + TZ_OFFSET)
end

local function log_timestamp(line)
	local y, mo, d, h, mi, s = tostring(line or ""):match(
		"^(%d%d%d%d)%-(%d%d)%-(%d%d) (%d%d):(%d%d):(%d%d)")
	if y then
		return os.time({ year = tonumber(y), month = tonumber(mo),
			day = tonumber(d), hour = tonumber(h), min = tonumber(mi),
			sec = tonumber(s) })
	end
	y, mo, d, h, mi, s = tostring(line or ""):match(
		"^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
	if y then
		-- os.time interprets the broken-down time as local; the client
		-- timestamp is UTC, so subtract the local offset to recover epoch.
		return os.time({ year = tonumber(y), month = tonumber(mo),
			day = tonumber(d), hour = tonumber(h), min = tonumber(mi),
			sec = tonumber(s) }) - TZ_OFFSET
	end
	return nil
end

local function append_log_record(records, record)
	if record and #record.lines > 0 then
		record.order = #records + 1
		record.text = table.concat(record.lines, "\n")
		record.lines = nil
		records[#records + 1] = record
	end
end

local function parse_log_records(content, records)
	local current

	for line in (tostring(content or "") .. "\n"):gmatch("(.-)\n") do
		if line ~= "" then
			local timestamp = log_timestamp(line)
			if timestamp ~= nil then
				append_log_record(records, current)
				current = { timestamp = timestamp, lines = { line } }
			elseif current then
				current.lines[#current.lines + 1] = line
			else
				-- A tail can begin in the middle of a multiline error. Keep that
				-- continuation together instead of sorting each line separately.
				current = { timestamp = nil, lines = { line } }
			end
		end
	end

	append_log_record(records, current)
end

function M.merge_log_files(paths, max_lines)
	local records = {}
	for _, item in ipairs(paths or {}) do
		local path, utc
		if type(item) == "table" then
			path = item.path
			utc = item.utc
		else
			path = item
			utc = false
		end
		local content = M.read_log_file(path, max_lines)
		if utc then
			content = content:gsub(LOG_TS_PAT, utc_to_local_ts)
		end
		parse_log_records(content, records)
	end

	table.sort(records, function(a, b)
		local ta, tb = a.timestamp, b.timestamp
		if ta == tb then
			return a.order < b.order
		end
		if ta == nil then
			return true
		end
		if tb == nil then
			return false
		end
		return ta < tb
	end)

	local output = {}
	for _, record in ipairs(records) do
		output[#output + 1] = record.text
	end
	return table.concat(output, "\n")
end


-- ---------- Config editor: UCI <-> TOML text round-trip ----------
-- Shared by the controller endpoint and the settings model: the editor never
-- touches /tmp/vnt2cli.toml itself (that file is re-exported from UCI on every
-- start). Saving is a partial merge - only keys present in the text are
-- written back to UCI, every other key keeps its value.

local function trim(value)
	return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local TOML_EDIT_STR_KEYS = {
	subscription = true,
	network_code = true,
	ip = true,
	device_mode = true,
	tun_name = true,
	device_id = true,
	device_name = true,
	outbound_interface = true,
	password = true,
	cert_mode = true,
	event_script = true
}

local TOML_EDIT_LIST_KEYS = {
	server = true,
	peer_address = true,
	turn = true,
	punch_model = true,
	input = true,
	subnet_mapping = true,
	output = true,
	port_mapping = true,
	udp_stun = true,
	tcp_stun = true,
	tunnel_addr = true
}

local TOML_EDIT_BOOL_KEYS = {
	no_punch = true,
	ecmp = true,
	no_broadcast = true,
	allow_ikev2 = true,
	allow_wireguard = true,
	rtx = true,
	compress = true,
	fec = true,
	auto_sync_subnet = true,
	no_nat = true,
	allow_mapping = true
}

local TOML_EDIT_NUM_KEYS = {
	mtu = true,
	tunnel_port = true
}

local TOML_EDIT_KEY_ORDER = {
	"subscription", "server", "peer_address", "turn", "punch_model",
	"network_code", "ip", "no_punch", "ecmp", "no_broadcast", "allow_ikev2",
	"allow_wireguard", "rtx", "compress", "fec", "input",
	"subnet_mapping", "output", "auto_sync_subnet", "no_nat", "device_mode",
	"mtu", "port_mapping", "allow_mapping", "device_id", "device_name",
	"tun_name", "outbound_interface", "password", "cert_mode", "udp_stun",
	"tcp_stun", "tunnel_addr", "tunnel_port", "event_script"
}

local function toml_quote(value)
	local s = tostring(value or "")
	s = s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("[%z\r\n]", " ")
	return '"' .. s .. '"'
end

function M.toml_serialize_uci(uci)
	local section = uci:get_first("vnt2", "vnt2_cli")
	if not section then
		return tr("# vnt2_cli config section not found; please reinstall this plugin") .. "\n"
	end

	local out = {}
	out[#out + 1] = tr("# VNT client config (same source as the settings form; saving writes it back to the plugin config and queues a restart)")

	for _, key in ipairs(TOML_EDIT_KEY_ORDER) do
		local value = uci:get("vnt2", section, key)
		if value ~= nil and value ~= "" then
			if TOML_EDIT_BOOL_KEYS[key] then
				out[#out + 1] = key .. " = " .. (value == "1" and "true" or "false")
			elseif TOML_EDIT_LIST_KEYS[key] then
				local items = {}
				if type(value) == "table" then
					for _, item in ipairs(value) do
						item = trim(item)
						if item ~= "" then
							items[#items + 1] = toml_quote(item)
						end
					end
				elseif trim(tostring(value)) ~= "" then
					items[#items + 1] = toml_quote(trim(tostring(value)))
				end
				if #items > 0 then
					out[#out + 1] = key .. " = [" .. table.concat(items, ", ") .. "]"
				end
			elseif TOML_EDIT_NUM_KEYS[key] then
				local n = tonumber(trim(tostring(value)))
				if n then
					out[#out + 1] = key .. " = " .. tostring(math.floor(n))
				end
			else
				out[#out + 1] = key .. " = " .. toml_quote(trim(tostring(value)))
			end
		end
	end

	return table.concat(out, "\n") .. "\n"
end

local function toml_strip_comment(line)
	local out = {}
	local in_str = false
	local esc = false
	for i = 1, #line do
		local c = line:sub(i, i)
		if in_str then
			out[#out + 1] = c
			if esc then
				esc = false
			elseif c == "\\" then
				esc = true
			elseif c == '"' then
				in_str = false
			end
		else
			if c == "#" then
				break
			end
			out[#out + 1] = c
			if c == '"' then
				in_str = true
			end
		end
	end
	return table.concat(out)
end

local function toml_unquote(s)
	s = s:gsub("\\\\", "\001")
	s = s:gsub('\\"', '"')
	s = s:gsub("\001", "\\")
	return s
end

local function toml_parse_array(inner)
	local items = {}
	local pos = 1

	while pos <= #inner do
		local c = inner:sub(pos, pos)
		if c == " " or c == "\t" or c == "," then
			pos = pos + 1
		elseif c == '"' then
			pos = pos + 1
			local item = {}
			local esc = false
			local closed = false
			while pos <= #inner do
				local ch = inner:sub(pos, pos)
				if esc then
					item[#item + 1] = ch
					esc = false
					pos = pos + 1
				elseif ch == "\\" then
					item[#item + 1] = ch
					esc = true
					pos = pos + 1
				elseif ch == '"' then
					closed = true
					pos = pos + 1
					break
				else
					item[#item + 1] = ch
					pos = pos + 1
				end
			end
			if not closed then
				return nil
			end
			items[#items + 1] = toml_unquote(table.concat(item))
		else
			return nil
		end
	end

	return items
end

function M.toml_parse_config(text)
	local values = {}
	local unknown = {}
	local lineno = 0

	for line in tostring(text or ""):gmatch("[^\r\n]+") do
		lineno = lineno + 1
		local content = trim(toml_strip_comment(line))
		if content ~= "" then
			local key, val = content:match("^([A-Za-z_][A-Za-z0-9_]*)%s*=%s*(.-)$")
			val = val and trim(val) or ""
			if not key or val == "" then
				return nil, string.format(tr("Line %d is not a valid TOML key/value"), lineno)
			end
			if key == "no_tun" then
				return nil, tr("Deprecated key no_tun: use device_mode instead")
			end
			if not (TOML_EDIT_STR_KEYS[key] or TOML_EDIT_LIST_KEYS[key]
				or TOML_EDIT_BOOL_KEYS[key] or TOML_EDIT_NUM_KEYS[key]) then
				unknown[#unknown + 1] = string.format(tr("%s (line %d)"), key, lineno)
			elseif val:sub(1, 1) == "[" then
				if val:sub(-1) ~= "]" then
					return nil, string.format(tr("Line %d has an unclosed array"), lineno)
				end
				local items = toml_parse_array(val:sub(2, -2))
				if not items then
					return nil, string.format(tr("Line %d has an invalid array format"), lineno)
				end
				values[key] = items
			elseif val == "true" or val == "false" then
				if not TOML_EDIT_BOOL_KEYS[key] then
					return nil, string.format(tr("The key on line %d does not accept a boolean value"), lineno)
				end
				values[key] = (val == "true")
			elseif val:sub(1, 1) == '"' then
				if #val < 2 or val:sub(-1) ~= '"' then
					return nil, string.format(tr("Line %d has an unclosed string"), lineno)
				end
				if not TOML_EDIT_STR_KEYS[key] then
					return nil, string.format(tr("The key on line %d does not accept a string value"), lineno)
				end
				values[key] = toml_unquote(val:sub(2, -2))
			elseif val:match("^%d+$") then
				if not (TOML_EDIT_NUM_KEYS[key] or TOML_EDIT_STR_KEYS[key] or TOML_EDIT_LIST_KEYS[key]) then
					return nil, string.format(tr("The key on line %d does not accept a numeric value"), lineno)
				end
				values[key] = val
			else
				return nil, string.format(tr("Line %d has an invalid value type"), lineno)
			end
		end
	end

	return values, nil, unknown
end

local function toml_list_equal(current, items)
	local cur = {}
	if type(current) == "table" then
		for _, item in ipairs(current) do
			item = trim(item)
			if item ~= "" then
				cur[#cur + 1] = item
			end
		end
	elseif current ~= nil and trim(tostring(current)) ~= "" then
		cur[#cur + 1] = trim(tostring(current))
	end

	if #cur ~= #items then
		return false
	end
	for i, item in ipairs(items) do
		if cur[i] ~= item then
			return false
		end
	end
	return true
end

-- Cheap deterministic fingerprint of a blob of text. The settings model uses
-- it to tell whether the editor content a form posted is still exactly the
-- text the page rendered - the only reliable server side way to distinguish
-- "the user typed something" from "the pane merely shows the runtime snapshot
-- it loaded over XHR".
function M.text_fingerprint(text)
	text = tostring(text or "")
	local sum, rolling = 0, 0
	for i = 1, #text do
		local b = string.byte(text, i)
		sum = (sum + b * (i % 97 + 1)) % 2147483647
		rolling = (rolling * 31 + b) % 2147483647
	end
	return string.format("%d.%d.%d", #text, sum, rolling)
end

-- Partial merge: only keys present in the text are considered, and only keys
-- whose value actually differs are written; the stored configuration is never
-- touched by a save that changes nothing.
--
-- do_commit defaults to true for the standalone editor endpoint; the settings
-- model passes false so the merge joins the form's own UCI transaction instead
-- of being committed by a second cursor the map would overwrite afterwards.
function M.toml_apply_to_uci(uci, values, do_commit)
	local section = uci:get_first("vnt2", "vnt2_cli")
	if not section then
		return nil, tr("vnt2_cli config section not found")
	end

	if values.device_mode and values.device_mode ~= "no"
		and values.device_mode ~= "tun" and values.device_mode ~= "tap" then
		return nil, tr("device_mode only supports no, tun, tap")
	end
	if values.cert_mode and values.cert_mode ~= ""
		and values.cert_mode ~= "skip" and values.cert_mode ~= "standard"
		and not values.cert_mode:match("^finger:[0-9a-fA-F]+$") then
		return nil, tr("cert_mode only supports skip, standard, or finger:<hash>")
	end
	if values.mtu then
		local n = tonumber(values.mtu)
		if not n or math.floor(n) ~= n or n < 1 or n > 65535 then
			return nil, tr("mtu must be an integer from 1 to 65535")
		end
	end
	if values.tunnel_port then
		local n = tonumber(values.tunnel_port)
		if not n or n < 0 or n > 65535 then
			return nil, tr("tunnel_port must be an integer from 0 to 65535")
		end
	end
	if values.tunnel_addr and #values.tunnel_addr > 0 and values.tunnel_port then
		return nil, tr("tunnel_addr and tunnel_port are mutually exclusive and cannot both be set")
	end

	-- Partial merge: only keys present in the text are considered, and only
	-- keys whose value actually differs are written; the stored configuration
	-- is never touched by a save that changes nothing.
	local applied = 0
	local changed_keys = {}
	for _, key in ipairs(TOML_EDIT_KEY_ORDER) do
		local value = values[key]
		if value ~= nil then
			if TOML_EDIT_BOOL_KEYS[key] then
				local want = (value == true) and "1" or "0"
				if uci:get("vnt2", section, key) ~= want then
					uci:set("vnt2", section, key, want)
					applied = applied + 1
					changed_keys[#changed_keys + 1] = key
				end
			elseif TOML_EDIT_NUM_KEYS[key] then
				local want = tostring(value)
				if uci:get("vnt2", section, key) ~= want then
					uci:set("vnt2", section, key, want)
					applied = applied + 1
					changed_keys[#changed_keys + 1] = key
				end
			elseif TOML_EDIT_LIST_KEYS[key] then
				local items = {}
				if type(value) == "table" then
					for _, item in ipairs(value) do
						item = trim(tostring(item))
						if item ~= "" then
							items[#items + 1] = item
						end
					end
				else
					local item = trim(tostring(value))
					if item ~= "" then
						items[#items + 1] = item
					end
				end
				if #items > 0 then
					-- Empty lists are never applied: the editor is documented
					-- as "keys present in the text are merged", and removing a
					-- parameter belongs to the settings form. A runtime
					-- snapshot that failed to serialize a list must not delete
					-- the stored one.
					if not toml_list_equal(uci:get("vnt2", section, key), items) then
						uci:delete("vnt2", section, key)
						uci:set_list("vnt2", section, key, items)
						applied = applied + 1
						changed_keys[#changed_keys + 1] = key
					end
				end
			else
				-- Same reason: an empty value in the text means "not present",
				-- not "delete this option". Deletion is the form's job.
				local s = trim(tostring(value))
				if s ~= "" and uci:get("vnt2", section, key) ~= s then
					uci:set("vnt2", section, key, s)
					applied = applied + 1
					changed_keys[#changed_keys + 1] = key
				end
			end
		end
	end

	if applied > 0 and do_commit ~= false then
		uci:commit("vnt2")
	end
	return true, applied, changed_keys
end

return M

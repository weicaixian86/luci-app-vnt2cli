local http = require "luci.http"
local fs = require "nixio.fs"
local nixio = require "nixio"
local util = require "luci.util"
local textutil = require "luci.model.vnt2_text"

local UPLOAD_DIR = "/etc/vnt2/upload"
local UPLOAD_PENDING_FILE = "/etc/vnt2/upload.pending"
local MAX_UPLOAD_SIZE = 256 * 1024 * 1024

local m = Map("vnt2")

-- Page-scoped CSS: pull the label column back to the left edge so the form
-- rows start at the section border instead of after a wide empty gutter.
m:section(SimpleSection).template = "vnt2/vnt2_form_css"

local function trim(v)
	if v == nil then
		return ""
	end

	local t = type(v)
	if t == "string" then
		return util.trim(v)
	end

	if t == "number" or t == "boolean" then
		return util.trim(tostring(v))
	end

	return ""
end

-- CBI validators may need values from sibling fields in the same form post.
local cbi_options = {}

-- Options whose stored value the request explicitly cleared. The post-save
-- audit restores every other list that lost its value during the save.
local authorized_clear = {}
local list_options = {}

-- Keys that the editor textarea actually changed during the current form
-- parse. Form widgets must not overwrite these values, because the rendered
-- form fields still carry the old UCI values and would undo the edit.
local text_changed_keys = {}

-- Bumped whenever the form save path or its audit log format changes. Every
-- form save logs it, so a report can be matched against the code that produced
-- it instead of guessing which build the device is running.
local FORM_BUILD = "2026-12-01.1"

-- Audit trail for config mutations: when a populated list gets cleared the
-- running log records who did it, so silent losses are diagnosable.
local function dump_posted(value)
	if type(value) == "table" then
		local items = {}
		for i, item in ipairs(value) do
			items[i] = tostring(item)
		end
		return "[" .. table.concat(items, "|") .. "]"
	end
	return tostring(value)
end

-- Diagnostic: every key of this request that belongs to one widget. Knowing
-- which of <cbid>, <cbid>.__stored, <cbid>.__empty and <cbid>.__diag actually
-- arrived tells whether the browser hydrated the widget, which is impossible
-- to infer on the server side alone.
local function dump_post_keys(map, prefix)
	local keys = {}
	local ok, values = pcall(map.formvaluetable, map, prefix)
	if ok and type(values) == "table" then
		for key in pairs(values) do
			keys[#keys + 1] = tostring(key)
		end
	end
	table.sort(keys)
	return "{" .. table.concat(keys, ",") .. "}"
end
local function config_audit(message)
	local f = io.open("/tmp/vnt2-download.log", "a")
	if f then
		f:write(os.date("%Y-%m-%d %H:%M:%S") .. " config : " .. message .. "\n")
		f:close()
	end
end

-- Cheap deterministic fingerprint of a blob of text, exported by vnt2_text so
-- templates can stamp the text they render.


local function add_file_upload_handler(note_options)
	local fd, uploaded_name, staged_path, upload_size, upload_rejected
	local stat = fs.readfile("/proc/self/stat") or ""
	local pid = stat:match("^(%d+)") or tostring(os.time())

	local function set_note(message)
		for _, opt in ipairs(note_options or {}) do
			opt.value = message
		end
	end

	local function write_atomic(path, value)
		local temp = string.format("%s.%s.%s", path, pid, tostring(os.time()))
		if not fs.writefile(temp, value) then
			fs.remove(temp)
			return false
		end
		if not fs.chmod(temp, "0600") then
			fs.remove(temp)
			return false
		end
		if not os.rename(temp, path) then
			fs.remove(temp)
			return false
		end
		return true
	end

	local function new_staged_path()
		local base = string.format("%s/incoming.%s.%s", UPLOAD_DIR, pid, tostring(os.time()))
		local suffix = 0
		local path = base

		while fs.access(path) do
			suffix = suffix + 1
			path = string.format("%s.%s", base, tostring(suffix))
		end
		return path
	end

	if fs.mkdirr(UPLOAD_DIR) == nil then
		fs.mkdirr(UPLOAD_DIR)
	end
	fs.chmod(UPLOAD_DIR, "0700")

	http.setfilehandler(function(meta, chunk, eof)
		if not fd then
			if not meta then
				return
			end

			local raw_name = tostring(meta.file or "")
			uploaded_name = raw_name:match("([^/\\]+)$") or raw_name
			uploaded_name = uploaded_name:gsub("[\r\n%z]", "")
			uploaded_name = uploaded_name:gsub("[^%w%._-]", "_")
			if uploaded_name == "" then
				return
			end

			staged_path = new_staged_path()
			upload_size = 0
			upload_rejected = false
			fd = nixio.open(staged_path, "w")
			if not fd then
				set_note(translate("Error: unable to create upload staging file"))
				return
			end
		end

		if chunk and fd then
			upload_size = upload_size + #chunk
			if upload_size > MAX_UPLOAD_SIZE then
				upload_rejected = true
				fd:close()
				fd = nil
				fs.remove(staged_path)
				set_note(translate("Error: upload exceeds the 256 MiB limit"))
			else
				fd:write(chunk)
			end
		end

		if eof and fd then
			fd:close()
			fd = nil

			if upload_rejected then
				return
			end

			if not fs.chmod(staged_path, "0600") then
				fs.remove(staged_path)
				set_note(translate("Error: unable to secure upload staging file"))
				return
			end

			local marker = string.format(
				"time=%s\npath=%s\nname=%s\nsize=%s\n",
				tostring(os.time()),
				staged_path,
				uploaded_name,
				tostring(upload_size or 0)
			)
			if not write_atomic(UPLOAD_PENDING_FILE, marker) then
				fs.remove(staged_path)
				set_note(translate("Error: unable to queue background upload task"))
				return
			end

			set_note(translate("The uploaded file has been accepted and queued for background processing; check the runtime log for the installation result."))
		end
	end)
end

local function validate_nonempty(self, value)
	value = trim(value)
	if value == "" then
		return nil, translate("This field cannot be empty")
	end
	return value
end

local function normalized_list_values(value)
	local result = {}

	if type(value) == "string" then
		value = { value }
	end

	if type(value) ~= "table" then
		return result
	end

	for _, item in ipairs(value) do
		item = trim(item)
		if item ~= "" then
			result[#result + 1] = item
		end
	end

	return result
end

-- The page script reports a widget's item list as one value per line.
local function split_posted_values(value)
	if value == nil then
		return {}
	end

	local result = {}
	for line in tostring(value):gmatch("[^\r\n]+") do
		line = trim(line)
		if line ~= "" then
			result[#result + 1] = line
		end
	end
	return result
end

local function option_is_empty(value)
	if value == nil then
		return true
	end
	if type(value) == "table" then
		return #normalized_list_values(value) == 0
	end
	return trim(value) == ""
end

-- Compact single-line rendering of a value for the save audit. Secrets are
-- only reported by length so an audit line never leaks them into the log.
local function audit_value(option, value)
	if option == "password" or option == "subscription" then
		if option_is_empty(value) then
			return translate("empty")
		end
		return string.format(translate("set (%d)"), #tostring(type(value) == "table" and (value[1] or "") or value))
	end
	if type(value) == "table" then
		return "[" .. table.concat(normalized_list_values(value), "|") .. "]"
	end
	return tostring(value)
end

local function same_list(a, b)
	if #a ~= #b then
		return false
	end
	for i = 1, #a do
		if a[i] ~= b[i] then
			return false
		end
	end
	return true
end

local function validate_server_item(value, allow_udp)
	value = trim(value)
	if value == "" then
		return value
	end

	local scheme = value:match("^([a-zA-Z][a-zA-Z0-9+.-]*)://")
	local address = value
	if scheme then
		scheme = scheme:lower()
		if scheme ~= "quic" and scheme ~= "tcp" and scheme ~= "wss" and scheme ~= "dynamic"
			and not (allow_udp and scheme == "udp") then
			if allow_udp then
				return nil, translate("Direct-connect peer address protocol only supports tcp, udp or dynamic")
			end
			return nil, translate("Server address protocol only supports quic, tcp, wss or dynamic")
		end
		if scheme == "dynamic" then
			return value:match("^dynamic://.+$") and value or nil, translate("dynamic address cannot be empty")
		end
		address = value:gsub("^[a-zA-Z][a-zA-Z0-9+.-]*://", "")
	end

	if address:match("^%d+%.%d+%.%d+%.%d+:%d+$")
		or address:match("^%[[0-9a-fA-F:]+%]:%d+$")
		or address:match("^[%w._-]+:%d+$") then
		return value
	end

	return nil, translate("Invalid address format; supported formats include host:port, IPv4:port, [IPv6]:port or quic://host:port")
end

local function validate_peer_address(self, value)
	if type(value) == "table" then
		local values = normalized_list_values(value)
		if #values == 0 then
			return {}
		end

		local result = {}
		for _, item in ipairs(values) do
			local valid, err = validate_server_item(item, true)
			if not valid then
				return nil, err
			end
			result[#result + 1] = valid
		end
		return result
	end

	value = trim(value)
	if value == "" then
		return value
	end

	return validate_server_item(value, true)
end

local function validate_server(self, value)
	if type(value) == "table" then
		local values = normalized_list_values(value)
		if #values == 0 then
			return {}
		end

		local result = {}
		for _, item in ipairs(values) do
			local valid, err = validate_server_item(item)
			if not valid then
				return nil, err
			end
			if valid ~= "" then
				result[#result + 1] = valid
			end
		end
		return result
	end

	value = trim(value)
	if value == "" then
		return value
	end

	return validate_server_item(value)
end

local function socket_port(value)
	value = trim(value)
	local port = value:match("^%[[^%]]+%]:(%d+)$") or value:match("^[^:]+:(%d+)$")
	port = tonumber(port or "")
	if port and port >= 0 and port <= 65535 then
		return port
	end
	return nil
end

local function is_ipv4(value)
	local count = 0
	for part in value:gmatch("[^%.]+") do
		count = count + 1
		if not part:match("^%d+$") or #part > 3 or tonumber(part) > 255 then
			return false
		end
	end
	return count == 4 and not value:match("^%.") and not value:match("%.$")
end

local function valid_ipv6_part(part)
	if part == "" or part:match("^:") or part:match(":$") then
		return false, 0
	end

	local count = 0
	for group in part:gmatch("[^:]+") do
		if group ~= "v" and not group:match("^[0-9a-fA-F]+$") then
			return false, 0
		end
		if group ~= "v" and #group > 4 then
			return false, 0
		end
		count = count + 1
	end
	return count > 0, count
end

local function is_ipv6(value)
	if not value:find(":", 1, true) then
		return false
	end

	local normalized = value
	if value:find(".", 1, true) then
		local prefix, suffix = value:match("^(.*:)([^:]+)$")
		if not prefix or not is_ipv4(suffix) then
			return false
		end
		normalized = prefix .. "v:v"
	end

	local left, right = normalized:match("^(.-)::(.-)$")
	if left ~= nil then
		if normalized:match("::.*::") then
			return false
		end
		local left_ok, left_count = valid_ipv6_part(left)
		local right_ok, right_count = valid_ipv6_part(right)
		if (left ~= "" and not left_ok) or (right ~= "" and not right_ok) then
			return false
		end
		return (left_count + right_count) < 8
	end

	if normalized:match("^:") or normalized:match(":$") then
		return false
	end
	local ok, count = valid_ipv6_part(normalized)
	return ok and count == 8
end

local function is_domain(value)
	if #value == 0 or #value > 253 then
		return false
	end
	if value:find("..", 1, true) then
		return false
	end
	for label in value:gmatch("[^%.]+") do
		if #label > 63 or label:match("^-") or label:match("-$")
			or not label:match("^[A-Za-z0-9-]+$") then
			return false
		end
	end
	return not value:match("^%.") and not value:match("%.$")
end

local function validate_cidr(value)
	value = trim(value)
	if value == "" then
		return value
	end

	local address, prefix = value:match("^(%d+%.%d+%.%d+%.%d+)/(%d+)$")
	if address and is_ipv4(address) and tonumber(prefix) <= 32 then
		return value
	end

	return nil, translate("Invalid CIDR format, for example 10.26.0.0/24")
end

local function ipv4_network_key(value)
	local address, prefix = value:match("^(%d+%.%d+%.%d+%.%d+)/(%d+)$")
	local a, b, c, d = address:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	local ip = ((tonumber(a) * 256 + tonumber(b)) * 256 + tonumber(c)) * 256 + tonumber(d)
	local prefix_number = tonumber(prefix)
	local host_size = 2 ^ (32 - prefix_number)
	return math.floor(ip / host_size) * host_size .. "/" .. prefix
end

local function is_ipv4_or_cidr(value)
	return validate_cidr(value) or trim(value):match("^%d+%.%d+%.%d+%.%d+$")
end

local function validate_turn_item(value)
	value = trim(value)
	if value == "" then
		return value
	end
	local target, relay = value:match("^([^,]+),([^,]+)$")
	if not target or not relay or not is_ipv4_or_cidr(target) or not is_ipv4(trim(relay)) then
		return nil, translate("Invalid format; expected target IP/CIDR,relay server IPv4 address")
	end
	return value
end

local function validate_punch_model_item(value)
	value = trim(value)
	if value == "" then
		return value
	end
	local target, modes = value:match("^([^,]+),(.+)$")
	if not target or not is_ipv4_or_cidr(target) then
		return nil, translate("Invalid format; expected target IP/CIDR,IPv4Tcp,IPv4Udp and other punch modes")
	end
	for mode in modes:gmatch("[^,]+") do
		if mode ~= "IPv4Tcp" and mode ~= "IPv4Udp" and mode ~= "IPv6Tcp" and mode ~= "IPv6Udp" then
			return nil, translate("Punch modes only support IPv4Tcp, IPv4Udp, IPv6Tcp, IPv6Udp")
		end
	end
	return value
end

local function validate_subnet_mapping_item(value)
	value = trim(value)
	if value == "" then
		return value
	end

	local first, second = value:match("^([^,]+),([^,]+)$")
	if not first or not second
		or not validate_cidr(first) or not validate_cidr(second) then
		return nil, translate("Invalid format; expected mapped CIDR,actual CIDR")
	end
	local _, mapped_prefix = first:match("^(%d+%.%d+%.%d+%.%d+)/(%d+)$")
	local _, actual_prefix = second:match("^(%d+%.%d+%.%d+%.%d+)/(%d+)$")
	if tonumber(mapped_prefix) ~= tonumber(actual_prefix) then
		return nil, translate("Mapped CIDR and actual CIDR must have the same prefix length")
	end
	if ipv4_network_key(first) == ipv4_network_key(second) then
		return nil, translate("Mapped subnet and actual subnet cannot be the same")
	end
	return value
end

local function validate_subnet_mapping(self, value)
	if type(value) ~= "table" then
		return validate_subnet_mapping_item(value)
	end

	local result = {}
	local mapped_to_actual = {}
	local actual_to_mapped = {}
	for _, item in ipairs(normalized_list_values(value)) do
		local valid, err = validate_subnet_mapping_item(item)
		if not valid then
			return nil, err
		end

		local mapped, actual = valid:match("^([^,]+),([^,]+)$")
		local mapped_key = ipv4_network_key(mapped)
		local actual_key = ipv4_network_key(actual)
		if mapped_to_actual[mapped_key] and mapped_to_actual[mapped_key] ~= actual_key then
			return nil, translate("Conflicting mapped subnet exists")
		end
		if actual_to_mapped[actual_key] and actual_to_mapped[actual_key] ~= mapped_key then
			return nil, translate("Conflicting actual subnet mapping exists")
		end
		mapped_to_actual[mapped_key] = actual_key
		actual_to_mapped[actual_key] = mapped_key
		result[#result + 1] = valid
	end
	return result
end

local function validate_dynamic_items(item_validator)
	return function(self, value)
		if type(value) == "table" then
			local result = {}
			for _, item in ipairs(normalized_list_values(value)) do
				local valid, err = item_validator(item)
				if not valid then
					return nil, err
				end
				if valid ~= "" then
					result[#result + 1] = valid
				end
			end
			return result
		end
		return item_validator(value)
	end
end

local function validate_input_rule_item(value)
	value = trim(value)
	if value == "" then
		return value
	end
	if not value:match("^[^,]+,%s*%d+%.%d+%.%d+%.%d+$") then
		return nil, translate("Invalid format; expected CIDR,target virtual IP, for example 192.168.1.0/24,10.26.0.2")
	end
	return value
end

local function validate_port_mapping_item(value)
	value = trim(value)
	if value == "" then
		return value
	end
	if not value:match("^[%w]+://.+%-.+%-.+$") then
		return nil, translate("Invalid format; expected protocol://local listen address-target virtual IP-target mapped address")
	end
	return value
end

local function validate_cert_mode(self, value)
	value = trim(value)
	if value == "" then
		return value
	end
	if value == "skip" or value == "standard" or value:match("^finger:[0-9a-fA-F]+$") then
		return value
	end
	return nil, translate("Certificate verification mode only supports skip, standard or finger:fingerprint")
end

local function validate_stun_item(value)
	value = trim(value)
	if value == "" then
		return value
	end

	local host, port = value:match("^(.+):(%d+)$")
	if host then
		if tonumber(port) < 1 or tonumber(port) > 65535 then
			return nil, translate("STUN address port must be 1~65535")
		end
	else
		host = value
	end

	if not is_ipv4(host) and not is_ipv6(host) and not is_domain(host) then
		return nil, translate("STUN address must be a domain name, IPv4 or IPv6 address, optionally with a port")
	end
	return value
end

local function validate_virtual_ip(self, value)
	value = trim(value)
	if value == "" then
		return value
	end
	if is_ipv4(value) then
		return value
	end
	return validate_cidr(value)
end

local function validate_uint_range(minimum, maximum, message)
	return function(self, value)
		value = trim(value)
		if value == "" then
			return value
		end
		local n = tonumber(value)
		if n and math.floor(n) == n and n >= minimum and n <= maximum then
			return tostring(math.floor(n))
		end
		return nil, translate(message)
	end
end

local function current_option(self, option)
	local value
	local option_object = cbi_options[option]
	if option_object and type(option_object.formvalue) == "function" then
		local ok, result = pcall(option_object.formvalue, option_object, self.section)
		if ok then
			value = result
		end
	end
	if value == nil and self.map and type(self.map.formvalue) == "function" then
		local ok, result = pcall(self.map.formvalue, self.map, self.section, option)
		if ok then
			value = result
		end
	end
	if type(value) == "table" then
		value = value[1]
	end
	if value == nil then
		value = self.map.uci:get(self.map.config, self.section, option)
	end
	return trim(value)
end

local function bind_list_option(option)
	option.cfgvalue = function(self, section)
		-- Read the raw UCI value directly: MultiValue (and any widget whose
		-- cast is "string") makes AbstractValue.cfgvalue truncate a stored
		-- list to its first item, which left every firewall direction but the
		-- first unchecked after each page load.
		local value
		if self.tag_error[section] then
			value = self:formvalue(section)
		else
			value = self.map:get(section, self.alias or self.option)
		end
		local result = normalized_list_values(value)
		if #result == 0 then
			return nil
		end
		return result
	end

	option.write = function(self, section, value)
		local values = normalized_list_values(value)
		self.map.uci:delete(self.map.config, section, self.option)
		if #values > 0 then
			self.map.uci:set_list(self.map.config, section, self.option, values)
		end
		return true
	end

	option.remove = function(self, section)
		self.map.uci:delete(self.map.config, section, self.option)
	end

	-- Lists are built by client side widgets: the inputs only exist after
	-- cbi.js hydration replaced the placeholder markup, and the stored values
	-- are mirrored into <cbid>.__stored inputs rendered outside that
	-- placeholder so hydration can never remove them. An empty post is
	-- ambiguous - the user may have removed the last item, or the widget may
	-- never have reported its state - and writing an empty list would silently
	-- drop the stored configuration. The page script resolves it: __hyd says
	-- the widget took over, and __values then carries exactly what it holds
	-- (an empty value means the user removed every item). Server rendered
	-- widgets post __present instead, which always arrives when the widget is
	-- in the form. Without either signal the stored values win, and every
	-- decision is recorded in the log.
	option.__vnt2_managed_parse = true
	list_options[option.option] = true
	option.parse = function(self, section, novld)
		local cbid = self:cbid(section)
		local posted = self:formvalue(section)
		local values = normalized_list_values(posted)
		local stored = normalized_list_values(self.map:formvalue(cbid .. ".__stored"))
		-- Server rendered presence marker (multi value widgets): it always
		-- posts, so "marker without values" is a real user deselection.
		local present = self.map:formvalue(cbid .. ".__present") ~= nil
		local hyd = self.map:formvalue(cbid .. ".__hyd")
		local diag = self.map:formvalue(cbid .. ".__diag") or ""

		-- Map.parse runs Node.parse a second time with novld=true after
		-- on_after_save. The save-audit has already restored any list that was
		-- silently cleared during the first pass; letting the second pass run
		-- the same widget logic with the original form values would undo that
		-- correction, so managed lists must be a no-op during the re-parse.
		if novld then
			return nil
		end

		local function list_parse_audit(decision, extra)
			config_audit(string.format(translate("List parse %s [%s] hyd=%s values=%d stored=%d present=%s diag=%s post=%s%s"), tostring(self.option), decision, tostring(hyd), #values, #stored, tostring(present), tostring(diag), dump_post_keys(self.map, cbid), extra or ""))
		end

		-- The editor textarea merged this list first (in m.on_parse); the
		-- rendered form widget still carries the old stored items, so parsing
		-- it would overwrite the text edit. Skip the form and keep the edit.
		if text_changed_keys[self.option] then
			list_parse_audit(translate("text changed, skip"), translate(", keep the edited configuration value"))
			return nil
		end

		if hyd == "1" then
			-- The widget has hydrated and is authoritative: use its own item
			-- list verbatim. Empty authoritative lists are allowed because the
			-- JS only sets hyd=1 when the widget really took over.
			values = split_posted_values(self.map:formvalue(cbid .. ".__values"))
			list_parse_audit(translate("widget took over"), string.format(translate(", using __values=%d"), #values))
			authorized_clear[self.option] = true
		elseif #values == 0 and #stored > 0 and not present then
			list_parse_audit(translate("keep original values"))
			return nil
		end

		if #values == 0 then
			authorized_clear[self.option] = true
			if #stored > 0 then
				config_audit(string.format(translate("User cleared %s (had %d items, hyd=%s)"), tostring(self.option), #stored, tostring(hyd)))
			end
		end

		local result = values
		if type(self.validate) == "function" then
			local err
			result, err = self:validate(values, section)
			if not result then
				self:add_error(section, "invalid", err)
				return nil
			end
		end

		result = normalized_list_values(result)
		-- Idempotent: only touch UCI when the parsed list really differs from
		-- what is stored now, so saving an unchanged form neither rewrites the
		-- config nor marks the page as changed (which would queue a restart).
		local current = normalized_list_values(
			self.map.uci:get(self.map.config, section, self.option))
		if #result > 0 then
			if not same_list(current, result) then
				self:write(section, result)
				self.section.changed = true
				list_parse_audit(translate("write"), string.format(translate(", new value=%s"), dump_posted(result)))
			end
		elseif #current > 0 then
			self:remove(section)
			self.section.changed = true
			list_parse_audit(translate("delete"), string.format(translate(", cleared original %d items"), #current))
		end
	end
end

local function bind_dynamiclist(option)
	bind_list_option(option)
	-- Custom template: renders the current values as fallback hidden inputs
	-- inside the data-ui-widget div, so a form save cannot clear the list
	-- when cbi.js hydration never ran for the widget.
	option.template = "vnt2/dynlist"
end

-- LuCI deletes an option whenever its widget contributed no value to the
-- request: AbstractValue.parse removes rmempty/optional fields without a form
-- value and Flag.parse removes flags that lack the cbi.cbe existence marker.
-- Every widget on this page is hydrated asynchronously by cbi.js, so a submit
-- that races hydration (or follows a hydration error) carries no values at all
-- and would silently wipe the stored configuration. Treat "widget absent from
-- this request" as "keep the stored value"; a widget that is present but empty
-- still clears its field. List options carry their own parse that additionally
-- requires a positive "emptied" signal before dropping stored values.
local function keep_absent_options(section)
	local flag_prefix = FEXIST_PREFIX or "cbi.cbe."
	local flag_parse = Flag and Flag.parse or nil

	for _, opt in ipairs(section.children) do
		local name = opt.option
		if name and not opt.__vnt2_managed_parse
			and name ~= "upload_cli" and name ~= "_toml_edit" and name ~= "_upload_note_cli" then
			-- Flags carry their own parse (existence marker based); every other
			-- widget inherits AbstractValue.parse.
		local is_flag = opt.template == "cbi/fvalue"
		local base = (is_flag and flag_parse) or AbstractValue.parse

		-- FR1.2: a user who explicitly empties a plain field (clears the text,
		-- or empties a select/list) must have that parameter cleared in UCI.
		-- LuCI's default rmempty keeps the old value on an empty submission, so
		-- mark these fields optional: an empty post then removes the stored
		-- option instead of silently preserving it. Flags carry their own
		-- existence-marker (cbi.cbe) semantics and are left untouched.
		if not is_flag then
			opt.optional = true
		end

		opt.parse = function(self, sect, novld)
				-- The editor textarea merged this key first; the form field still
				-- carries the old rendered value, so parsing it would overwrite
				-- the text edit. Skip it and let the merged value persist.
				if text_changed_keys[self.option] then
					return nil
				end

				-- A widget took part in this request when it posted its value or
				-- (for flags, which post nothing while unchecked) its existence
				-- marker. Anything else never reached the browser form.
				local present = self:formvalue(sect) ~= nil
				if not present then
					present = self.map:formvalue(flag_prefix .. self.map.config
						.. "." .. tostring(sect) .. "." .. self.option) ~= nil
				end
				if not present then
					return nil
				end
				return base(self, sect, novld)
			end
		end
	end
end

local function bind_download_mirror(option)
	option:value("auto", translate("Auto"))
	option:value("gh-proxy", "gh-proxy")
	option:value("github", "GitHub")
	-- Keep legacy values visible for existing UCI configurations; init normalizes them.
	option:value("gitee", "Gitee")
	option:value("gitlab", "GitLab")
	option:value("cloudflare", "Cloudflare R2")
	option:value("custom", translate("Custom"))
	option.default = "auto"
	option.rmempty = false
end

local function bind_custom_download_mirror(option, mirror_option)
	option:depends(mirror_option, "custom")
	option.placeholder = "https://gh-proxy.com/"
	option.validate = function(self, value)
		value = trim(value)
		if value == "" then
			return nil, translate("A mirror URL is required when a custom mirror source is selected")
		end
		if not value:match("^https?://[^%s]+/?$") then
			return nil, translate("The custom mirror URL must start with http:// or https:// and must not contain spaces")
		end
		return value
	end
end

-- ==================== vnt2_cli ====================
;(function()
local w = m:section(TypedSection, "vnt2_cli")
w.anonymous = true
w.addremove = false

w:tab("general", translate("Basic Settings"))
w:tab("device", translate("Device and NIC"))
w:tab("tunnel", translate("Transport and Tunnel"))
w:tab("forward", translate("Subnet and Forwarding"))
w:tab("security", translate("Security"))
w:tab("edit", translate("Edit Config"))
w:tab("upload", translate("Upload Program"))

local enabled = w:taboption("general", Flag, "enabled", translate("Enable Client"))
enabled.rmempty = false
enabled.default = "0"
enabled.description = translate("When enabled, the plugin exports this page's configuration as the sole runtime config and starts vnt2_cli; save & apply restarts it via a background worker")
enabled.write = function(self, section, value)
	self.map.uci:set(self.map.config, section, self.option, value)
end

local network_code = w:taboption("general", Value, "network_code", translate("Network Code"))
network_code.placeholder = "your_network_code"
network_code.rmempty = true
network_code.description = translate("Devices with the same network code join the same virtual network; fill in at least one of network code and subscription URL")
network_code.validate = function(self, value)
	value = trim(value)
	if value ~= "" then
		return value
	end
	if trim(current_option(self, "subscription")) ~= "" then
		return value
	end
	return nil, translate("Fill in at least one of network code and subscription URL")
end

local subscription = w:taboption("general", Value, "subscription", translate("Subscription URL"))
subscription.placeholder = "vnt2://join/2/..."
subscription.rmempty = true
subscription.description = translate("Configuration source issued by the server; fields explicitly set on this page still override values delivered by the subscription")
cbi_options.subscription = subscription
subscription.validate = function(self, value)
	value = trim(value)
	if value == "" then
		if trim(current_option(self, "network_code")) ~= "" then
			return value
		end
		return nil, translate("Fill in at least one of network code and subscription URL")
	end
	if not value:match("^vnt2://.+") then
		return nil, translate("Subscription URL must start with vnt2://")
	end
	return value
end

local server = w:taboption("general", DynamicList, "server", translate("Server Address"))
server.placeholder = "quic://1.2.3.4:29872"
server.description = translate("Supports quic/tcp/wss/dynamic protocols; leave empty and set a fixed virtual IP for serverless mode")
bind_dynamiclist(server)
server.validate = validate_server

local peer_address = w:taboption("general", DynamicList, "peer_address", translate("Direct-Connect Peers"))
peer_address.placeholder = "1.2.3.4:29873"
peer_address.description = translate("Supports ip:port, tcp://, udp:// or dynamic://; the address port should be the peer's tunnel listen port")
bind_dynamiclist(peer_address)
peer_address.validate = validate_peer_address

local turn_rules = w:taboption("general", DynamicList, "turn", translate("Preferred Relay"))
turn_rules.placeholder = "10.26.0.0/24,10.26.0.2"
turn_rules.description = translate("Virtual IP of the preferred relay for the specified target IP/subnet; each item is target,relay IP; matching targets do not participate in punching")
bind_dynamiclist(turn_rules)
turn_rules.validate = validate_dynamic_items(validate_turn_item)

local punch_model = w:taboption("general", DynamicList, "punch_model", translate("Punch Mode Rules"))
punch_model.placeholder = "10.26.0.2,IPv4Udp"
punch_model.description = translate("Allowed punch methods for the specified target IP/subnet; each item is target,mode[,mode...]; modes are IPv4Tcp, IPv4Udp, IPv6Tcp, IPv6Udp")
bind_dynamiclist(punch_model)
punch_model.validate = validate_dynamic_items(validate_punch_model_item)

local ctrl_port = w:taboption("general", Value, "ctrl_port", translate("Control Port"))
ctrl_port.placeholder = "11233"
ctrl_port.datatype = "port"
ctrl_port.description = translate("The vnt2_cli control service only listens on 127.0.0.1; the runtime info page queries status via vnt2_ctrl")

local vnt2_cli_bin = w:taboption("general", Value, "vnt2_cli_bin", translate("vnt2_cli Binary Path"))
vnt2_cli_bin.placeholder = "/usr/bin/vnt2_cli"
vnt2_cli_bin.validate = validate_nonempty

local log_level = w:taboption("general", ListValue, "log_level", translate("Log Level"))
for _, lv in ipairs({ "error", "warn", "info", "debug", "trace" }) do
	log_level:value(lv, lv)
end
log_level.default = "info"

local download_mirror = w:taboption("general", ListValue, "download_mirror", translate("Download Mirror"))
bind_download_mirror(download_mirror)
local custom_download_mirror = w:taboption("general", Value, "custom_download_mirror", translate("Custom Mirror URL"))
bind_custom_download_mirror(custom_download_mirror, "download_mirror")

local upx_compress = w:taboption("general", Flag, "upx_compress", translate("Enable UPX Compression"))
upx_compress.rmempty = false
upx_compress.default = "0"
upx_compress.description = translate("Binaries downloaded or manually uploaded are compressed with UPX before installation into /usr/bin, significantly saving router storage (disabled by default; keep it off if problems occur on older kernels)")

local device_mode = w:taboption("device", ListValue, "device_mode", translate("Virtual NIC Mode"))
device_mode:value("tun", translate("tun (layer 3 NIC)"))
device_mode:value("tap", translate("tap (layer 2 NIC)"))
device_mode:value("no", translate("no (no virtual NIC)"))
device_mode.default = "tun"
device_mode.rmempty = false
device_mode.description = translate("In TUN/TAP mode the plugin automatically syncs the VNT2 network interface and firewall zone")

local tun_name = w:taboption("device", Value, "tun_name", translate("Virtual NIC Name"))
tun_name.placeholder = "vnt-tun"
tun_name.rmempty = true

local virtual_ip = w:taboption("device", Value, "ip", translate("Fixed Virtual IP"))
virtual_ip.placeholder = "10.26.0.2/24"
virtual_ip.rmempty = true
virtual_ip.description = translate("IP or CIDR (a bare IP defaults to /24); required in serverless or multi-server mode")
virtual_ip.validate = validate_virtual_ip

local device_name = w:taboption("device", Value, "device_name", translate("Device Name"))
device_name.rmempty = true
device_name.description = translate("When empty, the router hostname is used by default")

local device_id = w:taboption("device", Value, "device_id", translate("Device ID"))
device_id.rmempty = true
device_id.description = translate("When empty, an automatically generated persistent device ID (/etc/machine-id) is used")

local outbound_interface = w:taboption("device", Value, "outbound_interface", translate("Outbound Interface"))
outbound_interface.rmempty = true
outbound_interface.description = translate("Name of the outbound interface bound to external communication sockets; optional")

local mtu = w:taboption("device", Value, "mtu", translate("MTU"))
mtu.placeholder = "1400"
mtu.rmempty = true
mtu.validate = validate_uint_range(1, 65535, "MTU must be an integer from 1~65535")

local function add_flag(tab, name, label, description)
	local flag = w:taboption(tab, Flag, name, label)
	flag.rmempty = false
	flag.default = "0"
	if description then
		flag.description = translate(description)
	end
	flag.write = function(self, section, value)
		self.map.uci:set(self.map.config, section, self.option, value)
	end
	return flag
end

add_flag("tunnel", "rtx", translate("Enable quic optimized transport"), nil)
add_flag("tunnel", "compress", translate("Enable LZ4 compression"), nil)
add_flag("tunnel", "fec", translate("Enable FEC forward error correction"), "Consumes some bandwidth to improve network stability")
local no_punch = add_flag("tunnel", "no_punch", translate("Disable automatic P2P punching"), "Explicit direct-connect peer addresses can still connect")
local ecmp = add_flag("tunnel", "ecmp", translate("ECMP"), "Balance server-relayed flows across multiple servers and fail over automatically; requires a fixed virtual IP")
ecmp:depends(no_punch, "1")
add_flag("tunnel", "no_broadcast", translate("Disable virtual network broadcast/multicast forwarding"), nil)
add_flag("tunnel", "auto_sync_subnet", translate("Automatically sync outbound subnets"), "Automatically fetch and apply outbound subnets reported by other online nodes")
add_flag("tunnel", "no_nat", translate("Disable VNT2 built-in NAT"), "When enabled, the VNT2 firewall zone has masq=0 and system IPv4 forwarding is enabled; when disabled (default), masq=1")
add_flag("tunnel", "allow_ikev2", translate("Allow communication with IKEv2 clients"), nil)
add_flag("tunnel", "allow_wireguard", translate("Allow communication with WireGuard clients"), nil)

local tunnel_addr = w:taboption("tunnel", DynamicList, "tunnel_addr", translate("P2P Tunnel Listen Address"))
tunnel_addr.placeholder = "192.168.1.10:29873"
tunnel_addr.description = translate("At most one IPv4 and one IPv6 address, both must use the same port; mutually exclusive with the legacy tunnel port")
bind_dynamiclist(tunnel_addr)
tunnel_addr.validate = function(self, value)
	local values = normalized_list_values(value)
	local seen_ipv4 = false
	local seen_ipv6 = false
	local common_port
	local result = {}

	for _, item in ipairs(values) do
		local ipv4, ipv6, port
		local host, host_port = item:match("^([^:]+):(%d+)$")
		if host then
			ipv4 = host:match("^%d+%.%d+%.%d+%.%d+$")
			port = tonumber(host_port)
		else
			host, host_port = item:match("^%[([^%]]+)%]:(%d+)$")
			ipv6 = host
			port = tonumber(host_port)
		end

		if ipv4 and not is_ipv4(ipv4) then
			ipv4 = nil
		end
		if ipv6 and not is_ipv6(ipv6) then
			ipv6 = nil
		end
		if not port or port < 0 or port > 65535 or (not ipv4 and not ipv6) then
			return nil, translate("Tunnel address must be IPv4:port or [IPv6]:port; port 0 means automatic allocation")
		end
		if common_port and common_port ~= port then
			return nil, translate("All tunnel addresses must use the same port")
		end
		common_port = port
		if ipv4 then
			if seen_ipv4 then
				return nil, translate("Only one tunnel address per IP address family is allowed")
			end
			seen_ipv4 = true
		else
			if seen_ipv6 then
				return nil, translate("Only one tunnel address per IP address family is allowed")
			end
			seen_ipv6 = true
		end
		result[#result + 1] = item
	end

	return #result > 0 and result or value
end

local tunnel_port = w:taboption("tunnel", Value, "tunnel_port", translate("Legacy Tunnel Port"))
tunnel_port.placeholder = "29873"
tunnel_port.rmempty = true
tunnel_port.description = translate("Kept for compatibility only; cannot be set together with the tunnel listen address above")
tunnel_port.validate = validate_uint_range(0, 65535, "Tunnel port must be an integer from 0~65535")

local input_rules = w:taboption("forward", DynamicList, "input", translate("Inbound Listen Subnet"))
input_rules.placeholder = "192.168.1.0/24,10.26.0.2"
input_rules.description = translate("Point-to-network: send traffic for the specified subnet to the target node; each item is CIDR,target virtual IP")
bind_dynamiclist(input_rules)
input_rules.validate = validate_dynamic_items(validate_input_rule_item)

local output_rules = w:taboption("forward", DynamicList, "output", translate("Outbound Allowed Subnets"))
output_rules.placeholder = "0.0.0.0/0"
output_rules.description = translate("Point-to-network: allow forwarding for the specified subnets; each item is a CIDR")
bind_dynamiclist(output_rules)
output_rules.validate = validate_dynamic_items(validate_cidr)

local subnet_mapping = w:taboption("forward", DynamicList, "subnet_mapping", translate("Outbound Subnet Mapping"))
subnet_mapping.placeholder = "192.168.2.0/24,192.168.1.0/24"
subnet_mapping.description = translate("Translate the mapped subnet used by clients into the real subnet; both masks must be the same")
bind_dynamiclist(subnet_mapping)
subnet_mapping.validate = validate_subnet_mapping

local port_mapping = w:taboption("forward", DynamicList, "port_mapping", translate("Port Mapping"))
port_mapping.placeholder = "tcp://0.0.0.0:81-10.0.0.2-10.0.0.2:80"
port_mapping.description = translate("Format: protocol://local listen address-target virtual IP-target mapped address")
bind_dynamiclist(port_mapping)
port_mapping.validate = validate_dynamic_items(validate_port_mapping_item)

add_flag("forward", "allow_mapping", translate("Allow as port mapping exit"), "When enabled, other devices in the virtual network can use this device as a jump host to access other networks")

local vnt2_forward = w:taboption("forward", MultiValue, "vnt2_forward", translate("Firewall Forwarding Direction"))
vnt2_forward:value("vnt2fwlan", translate("VNT2 -> LAN"))
vnt2_forward:value("vnt2fwwan", translate("VNT2 -> WAN"))
vnt2_forward:value("lanfwvnt2", translate("LAN -> VNT2"))
vnt2_forward:value("wanfwvnt2", translate("WAN -> VNT2"))
vnt2_forward.description = translate("Allowed forwarding directions between VNT2 and LAN/WAN; unselected directions are not automatically allowed")
bind_list_option(vnt2_forward)
-- MultiValue.validate joins the selection into one delimiter-separated string,
-- which bind_list_option would store as a single list item containing spaces.
-- Keep the managed firewall directions a real UCI list instead.
vnt2_forward.template = "vnt2/multilist"
vnt2_forward.validate = function(self, value)
	local choices = {}
	for _, key in ipairs(self.keylist or {}) do
		choices[key] = true
	end

	local selected = {}
	local function add(item)
		item = trim(item)
		if item ~= "" and choices[item] and not util.contains(selected, item) then
			selected[#selected + 1] = item
		end
	end

	if type(value) == "table" then
		for _, item in ipairs(value) do
			for part in tostring(item):gmatch("%S+") do
				add(part)
			end
		end
	elseif value ~= nil then
		for part in tostring(value):gmatch("%S+") do
			add(part)
		end
	end

	return selected
end

local password = w:taboption("security", Value, "password", translate("Encryption Password"))
password.password = true
password.rmempty = true
password.description = translate("Encryption password for virtual network data; all devices in the same virtual network must use the same one")

local cert_mode = w:taboption("security", Value, "cert_mode", translate("Certificate Verification Mode"))
cert_mode.placeholder = "skip"
cert_mode.rmempty = true
cert_mode.description = translate("skip (default, skip verification), standard (system certificate verification) or finger:server certificate fingerprint")
cert_mode.validate = validate_cert_mode

local udp_stun = w:taboption("security", DynamicList, "udp_stun", translate("UDP STUN Address"))
udp_stun.placeholder = "stun.chat.bilibili.com"
udp_stun.description = translate("Used for UDP punching; leave empty to use the default STUN, port defaults to 3478 when omitted")
bind_dynamiclist(udp_stun)
udp_stun.validate = validate_dynamic_items(validate_stun_item)

local tcp_stun = w:taboption("security", DynamicList, "tcp_stun", translate("TCP STUN Address"))
tcp_stun.placeholder = "stun.nextcloud.com:443"
tcp_stun.description = translate("Used for TCP punching; leave empty to use the default STUN, port defaults to 3478 when omitted")
bind_dynamiclist(tcp_stun)
tcp_stun.validate = validate_dynamic_items(validate_stun_item)

local event_script = w:taboption("security", Value, "event_script", translate("Event Script"))
event_script.rmempty = true
event_script.description = translate("Path/command of a script invoked with arguments on NIC creation, disconnect, successful reconnect or IP change; optional")

local toml_edit = w:taboption("edit", DummyValue, "_toml_edit")
toml_edit.rawhtml = true
toml_edit.template = "vnt2/vnt2_toml_edit"

local cli_upload = w:taboption("upload", FileUpload, "upload_cli")
cli_upload.optional = true
cli_upload.default = ""
cli_upload.template = "vnt2/other_upload"

local cli_upload_note = w:taboption("upload", DummyValue, "_upload_note_cli")
cli_upload_note.rawhtml = true
cli_upload_note.template = "vnt2/other_dvalue"
cbi_options.cli_upload_note = cli_upload_note

keep_absent_options(w)
end)()

add_file_upload_handler({
	cbi_options.cli_upload_note
})

-- ---------- save audit ----------
-- The stored configuration is captured before anything in this request can
-- change it and compared again once the map has saved: every list that lost
-- its value without the request asking for it is written back. This is the
-- last line of defence against a silent loss and it does not depend on which
-- code path dropped the value - a widget that posted nothing, a merge that
-- skipped a key, or a CBI rule that removed an option it thought was empty.
local save_sid = nil
local save_before = nil

local function capture_save_state()
	save_sid = m.uci:get_first("vnt2", "vnt2_cli")
	save_before = save_sid and m.uci:get_all("vnt2", save_sid) or nil
end

m.on_after_save = function()
	if not save_sid or not save_before then
		return
	end

	local now = m.uci:get_all("vnt2", save_sid) or {}
	local restored = {}
	local changed = {}

	for key, before in pairs(save_before) do
		if key:sub(1, 1) ~= "." then
			local after = now[key]
			if option_is_empty(after) and not option_is_empty(before) then
				if list_options[key] and not authorized_clear[key] then
					m.uci:delete("vnt2", save_sid, key)
					if type(before) == "table" then
						local items = normalized_list_values(before)
						if #items > 0 then
							m.uci:set_list("vnt2", save_sid, key, items)
						end
					else
						m.uci:set("vnt2", save_sid, key, tostring(before))
					end
					restored[#restored + 1] = string.format(translate("%s(%d items)"), key, #normalized_list_values(before))
				else
					changed[#changed + 1] = string.format(translate("%s was cleared"), key)
				end
			else
				local was = audit_value(key, before)
				local is = audit_value(key, after)
				if was ~= is then
					changed[#changed + 1] = key .. ": " .. was .. " → " .. is
				end
			end
		end
	end

	if #restored > 0 then
		table.sort(restored)
		config_audit(string.format(translate("Save audit: restored cleared %s (not cleared by this request)"), table.concat(restored, ", ")))
		-- The restores above were written after Map.parse had already taken its
		-- UCI savepoint (uci:save runs before on_after_save). LuCI's deferred
		-- apply commits from that savepoint, not from the live cursor, so the
		-- corrected lists would otherwise be thrown away by the later commit.
		-- Re-take the savepoint so the restored values actually persist.
		m.uci:save("vnt2")
	end
	if #changed > 0 then
		table.sort(changed)
		config_audit(string.format(translate("Save audit: changes %s"), table.concat(changed, "; ")))
	end
end

-- The edit-config tab's textarea posts with the form (name=_toml_editor_text).
-- Save its content before the form options parse. Keys that the text actually
-- changed are then skipped by the form widgets, because those widgets still
-- carry the old rendered values and would otherwise overwrite the edit. Only
-- text the user actually edited participates - an untouched runtime snapshot
-- must never overwrite the stored configuration.
m.on_parse = function()
	-- Reset per-request state. Stale keys from a previous save must not
	-- cause unrelated form fields to be skipped on this request.
	text_changed_keys = {}

	-- Snapshot first: the audit compares the state before this request
	-- against the state the map saved, which is what makes a silent loss
	-- visible instead of merely suspected.
	capture_save_state()

	-- The editor textarea posts with every form save, so its presence marks a
	-- real POST (page views never carry it). Log the build once per save.
	if http.formvalue("_toml_editor_text") ~= nil then
		config_audit(string.format(translate("Form save started (build=%s)"), FORM_BUILD))
	end

	local content = http.formvalue("_toml_editor_text")
	if type(content) == "table" then
		content = table.concat(content, "\n")
	end
	content = tostring(content or ""):gsub("%z", "")

	if trim(content) == "" then
		return
	end

	-- The merge must run on the map's own cursor and must not commit early:
	-- a second cursor would write a delta the map's later commit overwrites,
	-- which is why the edited text silently vanished on save & apply.
	local rendered = http.formvalue("_toml_editor_text_fingerprint")
	if rendered ~= nil and textutil.text_fingerprint(content) == tostring(rendered) then
		return
	end

	-- The JS dirty flag is set on input/change, but LuCI's cbi_submit()
	-- calls form.submit() directly and that does NOT dispatch a submit event,
	-- so the capture-phase syncDirty() may be missed. The original purpose of
	-- the flag was to avoid overwriting stored config with a runtime snapshot
	-- loaded by "Reload". We achieve the same protection server-side by
	-- comparing the posted text against the current runtime snapshot.
	local snapshot = ""
	local stat = fs.stat("/tmp/vnt2cli.toml")
	if stat and stat.type == "reg" and (tonumber(stat.size) or 0) > 0 then
		snapshot = textutil.sanitize_text(fs.readfile("/tmp/vnt2cli.toml") or "")
	end
	if snapshot ~= "" and textutil.text_fingerprint(content) == textutil.text_fingerprint(snapshot) then
		config_audit(translate("Edit config saved with form: text matches the runtime snapshot (not edited); not written"))
		return
	end

	local values, err = textutil.toml_parse_config(content)
	if not values then
		config_audit(string.format(translate("Edit config saved with form: parse failed (%s); text not written"), tostring(err)))
		return
	end

	local ok, applied, changed_keys = textutil.toml_apply_to_uci(m.uci, values, false)
	if not ok then
		config_audit(string.format(translate("Edit config save with form failed: %s"), tostring(applied)))
		return
	end
	if type(changed_keys) == "table" then
		for _, key in ipairs(changed_keys) do
			text_changed_keys[key] = true
		end
	end
	if applied > 0 then
		config_audit(string.format(translate("Edit config saved with form: merged %d keys (others unchanged)"), applied))
	else
		config_audit(translate("Edit config saved with form: text had no actual changes; not written"))
	end
end

return m

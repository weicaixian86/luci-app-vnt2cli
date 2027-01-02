#!/bin/sh
# Assertions for the LuCI controller, models and views.
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PKG_DIR="${1:-}"
if [ -z "$PKG_DIR" ]; then
	for candidate in $(find "${REPO_ROOT}" -name Makefile -type f); do
		if tr -d '\r' <"$candidate" | grep -q '^PKG_NAME:=luci-app-vnt2cli[[:space:]]*$'; then
			PKG_DIR="$(dirname "$candidate")"
			break
		fi
	done
fi
CTRL="${PKG_DIR}/luasrc/controller/vnt2.lua"
MODEL="${PKG_DIR}/luasrc/model/cbi/vnt2.lua"
STATUSMODEL="${PKG_DIR}/luasrc/model/cbi/vnt2_status.lua"
TEXT="${PKG_DIR}/luasrc/model/vnt2_text.lua"
STATUS="${PKG_DIR}/luasrc/view/vnt2/vnt2_status.htm"
LOGVIEW="${PKG_DIR}/luasrc/view/vnt2/vnt2_runtime_log.htm"

failures=0
checks=0

assert_contains() {
	if grep -qF -- "$2" "$1"; then
		checks=$((checks + 1))
	else
		echo "FAIL: $3"
		failures=$((failures + 1))
	fi
}

assert_not_contains() {
	if grep -qF -- "$2" "$1"; then
		echo "FAIL: $3"
		failures=$((failures + 1))
	else
		checks=$((checks + 1))
	fi
}

# --- menu and pages ---
assert_contains "$CTRL" '"admin", "vpn", "vnt2"' "menu entry under VPN"
assert_contains "$CTRL" 'cbi("vnt2"), _("Plugin Settings")' "plugin settings page registered"
assert_contains "$CTRL" 'cbi("vnt2_status"), _("Runtime Info")' "runtime info page registered as cbi form"
assert_contains "$CTRL" 'cbi("vnt2_runtime_log")' "runtime log page registered"
assert_contains "$MODEL" 'w.anonymous = true' "settings section has no title"
assert_not_contains "$CTRL" "act_config_" "config management endpoints removed"
assert_not_contains "$CTRL" "vnt2_config" "config management page references removed"
if [ ! -f "${PKG_DIR}/luasrc/view/vnt2/vnt2_config.htm" ]; then
	checks=$((checks + 1))
else
	echo "FAIL: vnt2_config.htm must be removed"
	failures=$((failures + 1))
fi
assert_not_contains "$MODEL" "vnt2/vnt2_status" "status card moved off the basic settings page"

# --- status endpoint ---
assert_contains "$CTRL" 'e.cli_target_tag = FIXED_VNT2_VERSION' "status shows fixed target version"
assert_contains "$CTRL" 'act_status()' "status endpoint exists"
assert_not_contains "$CTRL" 'conf_file' "no config-file selection in status"
assert_not_contains "$CTRL" 'get_active_conf' "no active config helper"
assert_not_contains "$CTRL" 'web_url' "no web access address in status"
assert_not_contains "$CTRL" 'check_preview' "no preview version query"
assert_not_contains "$CTRL" 'PREVIEW_STATE_FILE' "no preview state file"

# --- vnt2_ctrl queries ---
assert_contains "$CTRL" 'query_ctrl' "control query helper exists"
assert_contains "$CTRL" "timeout 5 %s -p %d %s" "ctrl queries wrapped in 5s timeout with explicit port"
assert_contains "$CTRL" 'parse_ctrl_info' "control info parsed into fields"
assert_contains "$CTRL" 'textutil.sanitize_text(out)' "ctrl output ANSI-stripped"
assert_contains "$CTRL" 'act_ctrl_query()' "clients/route endpoint exists"

# --- toml editor round-trip ---
assert_contains "$CTRL" 'function act_toml_read()' "toml read endpoint implemented"
assert_contains "$CTRL" 'function act_toml_save()' "toml save endpoint implemented"
assert_contains "$CTRL" 'toml_serialize_uci' "editor reads serialize UCI to TOML"
assert_contains "$CTRL" 'toml_parse_config' "editor save parses TOML text"
assert_contains "$CTRL" 'toml_apply_to_uci' "editor save writes back to UCI"
assert_contains "$TEXT" 'ecmp = true' "ecmp is a TOML boolean key"
assert_contains "$CTRL" 'queue_restart' "editor save queues a client restart"
assert_contains "$CTRL" 'partial merge' "editor save is a partial merge"
assert_contains "$CTRL" '/tmp/vnt2cli.toml' "editor read pulls the runtime toml file"
assert_not_contains "$CTRL" 'uci:delete' "editor no longer clears omitted keys"
assert_contains "$TEXT" 'Deprecated key no_tun' "editor rejects deprecated no_tun key"
assert_contains "$TEXT" 'tunnel_addr and tunnel_port are mutually exclusive' "editor enforces tunnel mutual exclusion"
assert_contains "$MODEL" 'textutil.text_fingerprint(content) == tostring(rendered)' "form save merges the editor text only when the user edited it"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'name="_toml_editor_text"' "editor textarea posts with the form"
assert_contains "$MODEL" 'textutil.toml_apply_to_uci(m.uci, values, false)' "form save merges through the map's own UCI cursor without committing early"
assert_contains "$MODEL" '_toml_editor_text_fingerprint' "form save compares the posted text against the rendered one"
assert_contains "$MODEL" 'w:tab("edit", translate("Edit Config"))' "edit config tab registered"
assert_contains "$MODEL" 'vnt2/vnt2_toml_edit' "edit tab renders the editor template"
assert_contains "$MODEL" 'vnt2/vnt2_form_css' "form css compaction template attached"
assert_contains "$MODEL" 'vnt2/dynlist' "dynamic lists use the fallback-values template"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'input type="hidden"' "dynlist fallback inputs render current values"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'name="<%=cbid%>.__hyd"' "dynlist posts the widget takeover flag"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'name="<%=cbid%>.__values"' "dynlist posts the widget's own item list"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'data-vnt2-hyd' "dynlist takeover flag is filled by the page script"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'vnt2Placeholder' "dynlist remembers the placeholder node to detect hydration"
assert_not_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'name="<%=cbid%>" value=""' "dynlist no longer posts a blank value under the option name"
assert_contains "$MODEL" 'if hyd == "1" then' "dynlist only clears a list the widget was seen holding"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" "data-touched', '1'" "dynlist only trusts a removal the user triggered"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/dynlist.htm" 'vnt2DynlistRepair' "dynlist refills a widget that came up empty although values are stored"
assert_contains "$MODEL" 'dump_post_keys' "an empty list post dumps the keys that actually arrived"
assert_contains "$MODEL" 'split_posted_values(self.map:formvalue(cbid .. ".__values"))' "an authoritative widget post replaces the posted values"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/multilist.htm" '__present' "multi value template posts a server-rendered presence marker"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/multilist.htm" 'name="<%=cbid%>.__stored"' "multi value template mirrors the stored values outside the widget"
assert_contains "$MODEL" 'option.__vnt2_managed_parse = true' "list options take over parsing to guard stored values"
assert_contains "$MODEL" 'list_parse_audit(translate("keep original values"))' "an empty list post keeps the stored values and logs why"
assert_contains "$MODEL" 'm.on_after_save = function()' "every save is audited against the state it started from"
assert_contains "$MODEL" 'capture_save_state()' "the audit snapshots the section before anything in the request changes it"
assert_contains "$MODEL" 'local authorized_clear = {}' "a list is only left empty when the request asked for it"
assert_contains "$MODEL" 'list_options[option.option] = true' "list options are known to the post-save audit"
assert_contains "$MODEL" 'Save audit: restored cleared' "a silently emptied list is restored and reported"
assert_contains "$TEXT" 'M.text_fingerprint' "text fingerprints are shared with the templates"
assert_contains "$MODEL" 'if #values == 0 then' "empty list posts keep the stored value"
assert_contains "$MODEL" 'self.map:formvalue(cbid .. ".__stored")' "list parse falls back to the server-rendered stored values"
assert_contains "$MODEL" 'local FORM_BUILD = "' "every form save logs the build it came from"
assert_contains "$MODEL" 'Form save started (build=%s)' "the build marker is written once per save"
assert_contains "$MODEL" 'value = self.map:get(section, self.alias or self.option)' "list options read raw UCI values, not cast-truncated ones"
assert_contains "$MODEL" 'vnt2/multilist' "firewall directions use the list-safe template"
assert_contains "$MODEL" 'keep_absent_options(w)' "form keeps stored values when a widget is absent from the request"
assert_contains "$MODEL" 'FEXIST_PREFIX or "cbi.cbe."' "flag widgets are guarded by their existence marker"
assert_contains "$MODEL" 'return base(self, sect, novld)' "guarded widgets still run the stock parse when present"
assert_contains "$MODEL" 'vnt2_forward.validate = function(self, value)' "firewall directions keep list semantics on save"
assert_contains "$MODEL" 'bind_list_option(vnt2_forward)' "forwarding multi-value keeps its own template"
assert_contains "$MODEL" 'w:tab("upload", translate("Upload Program"))' "upload tab still registered"
if [ -f "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" ]; then
	checks=$((checks + 1))
else
	echo "FAIL: vnt2_toml_edit.htm template missing"
	failures=$((failures + 1))
fi
edit_line=$(grep -n 'w:tab("edit"' "$MODEL" | head -n1 | cut -d: -f1)
upload_line=$(grep -n 'w:tab("upload"' "$MODEL" | head -n1 | cut -d: -f1)
if [ -n "$edit_line" ] && [ -n "$upload_line" ] && [ "$edit_line" -lt "$upload_line" ]; then
	checks=$((checks + 1))
else
	echo "FAIL: edit tab must come before the upload tab"
	failures=$((failures + 1))
fi
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'toml_save' "editor template posts to save endpoint"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'vnt2TomlReload' "editor template offers reload"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'cbi-tab-active' "editor reloads when its tab is activated"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'pageshow' "stale back/forward cache restores trigger a reload"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'setBaseline' "the editor remembers the text the server put into it"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'syncDirty' "submit compares the text against that baseline"
assert_contains "${PKG_DIR}/luasrc/view/vnt2/vnt2_toml_edit.htm" 'document.addEventListener("submit"' "the dirty flag is settled before the browser serialises the form"

# --- logs ---
assert_contains "$CTRL" '/tmp/logs/vnt2.log' "client log path"
assert_contains "$CTRL" '/tmp/vnt2-download.log' "download log path"
assert_contains "$CTRL" 'vnt2%.%d+%.log' "clear removes rotated client logs"
assert_contains "$LOGVIEW" '/tmp/logs/vnt2.log' "log view reads client log"

# --- basic settings model: full FileConfig field set ---
assert_contains "$MODEL" 'TypedSection, "vnt2_cli"' "settings bound to vnt2_cli section"
assert_contains "$MODEL" '"network_code"' "network_code field present"
assert_contains "$MODEL" '"subscription"' "subscription field present"
assert_contains "$MODEL" '"server"' "server list field present"
assert_contains "$MODEL" '"peer_address"' "peer_address list field present"
assert_contains "$MODEL" '"device_mode"' "device_mode field present"
assert_contains "$MODEL" '"tun_name"' "tun_name field present"
assert_contains "$MODEL" '"ip", translate("Fixed Virtual IP")' "virtual ip field present"
assert_contains "$MODEL" '"device_name"' "device_name field present"
assert_contains "$MODEL" '"device_id"' "device_id field present"
assert_contains "$MODEL" '"outbound_interface"' "outbound_interface field present"
assert_contains "$MODEL" '"mtu"' "mtu field present"
assert_contains "$MODEL" '"rtx"' "rtx flag present"
assert_contains "$MODEL" '"compress"' "compress flag present"
assert_contains "$MODEL" '"fec"' "fec flag present"
assert_contains "$MODEL" '"no_punch"' "no_punch flag present"
assert_contains "$MODEL" '"ecmp"' "ecmp flag present"
assert_contains "$MODEL" 'ecmp:depends(no_punch, "1")' "ecmp flag is shown only when automatic P2P is disabled"
assert_contains "$MODEL" '"Balance server-relayed flows across multiple servers and fail over automatically; requires a fixed virtual IP"' "ecmp description present"
assert_contains "$MODEL" '"no_broadcast"' "no_broadcast flag present"
assert_contains "$MODEL" '"auto_sync_subnet"' "auto_sync_subnet flag present"
assert_contains "$MODEL" '"allow_ikev2"' "allow_ikev2 flag present"
assert_contains "$MODEL" '"allow_wireguard"' "allow_wireguard flag present"
assert_contains "$MODEL" '"allow_mapping"' "allow_mapping flag present"
assert_contains "$MODEL" '"no_nat"' "no_nat flag present"
assert_contains "$MODEL" '"input"' "input list field present"
assert_contains "$MODEL" '"output"' "output list field present"
assert_contains "$MODEL" '"subnet_mapping"' "subnet_mapping list field present"
assert_contains "$MODEL" '"port_mapping"' "port_mapping list field present"
assert_contains "$MODEL" '"password"' "password field present"
assert_contains "$MODEL" '"cert_mode"' "cert_mode field present"
assert_contains "$MODEL" '"udp_stun"' "udp_stun list field present"
assert_contains "$MODEL" '"tcp_stun"' "tcp_stun list field present"
assert_contains "$MODEL" '"tunnel_addr"' "tunnel_addr list field present"
assert_contains "$MODEL" '"tunnel_port"' "tunnel_port field present"
assert_contains "$MODEL" '"event_script"' "event_script field present"
assert_contains "$MODEL" '"vnt2_forward"' "firewall forwarding directions present"
assert_contains "$MODEL" '"ctrl_port", translate("Control Port")' "control port input present"
assert_contains "$MODEL" '"vnt2_cli_bin", translate("vnt2_cli Binary Path")' "cli binary path input present"
assert_contains "$MODEL" '127.0.0.1' "control port description documents loopback-only binding"
assert_contains "$MODEL" "Fill in at least one of network code and subscription URL" "identity cross-validation present"
assert_not_contains "$MODEL" 'conf_file' "no config-file selector in model"
assert_not_contains "$MODEL" 'web_token' "no web token field"
assert_not_contains "$MODEL" 'web_port' "no web port field"
assert_not_contains "$MODEL" 'generate_web_token' "no web token generator"
assert_not_contains "$MODEL" 'vnt2_config' "no stale config page references in model"

# --- status view ---
assert_contains "$STATUSMODEL" 'SimpleForm("vnt2", translate("Runtime Info"))' "runtime info page uses the standard form chrome"
assert_contains "$STATUSMODEL" 'Template("vnt2/vnt2_status")' "runtime info page embeds the status template"
assert_contains "$STATUS" 'Running Status' "status card title"
assert_contains "$STATUS" 'Virtual network' "virtual network card"
assert_contains "$STATUS" 'fieldset class="cbi-section' "cards use theme section styling"
assert_contains "$STATUS" 'Client is not running' "lists hidden with a hint when client stopped"
assert_contains "$STATUS" 'vnt2_clients_card' "list cards have toggle ids"
assert_contains "$STATUS" 'Node list' "clients list card"
assert_contains "$STATUS" 'Route list' "routes list card"
assert_contains "$STATUS" 'escapeHtml' "dynamic text escaped in JS"
assert_not_contains "$STATUS" 'token' "no token in status view"
assert_not_contains "$STATUS" 'preview' "no preview in status view"

# --- log text module ---
assert_contains "$TEXT" 'sanitize_text' "ANSI stripping helper exists"
assert_contains "$TEXT" 'vnt2_cli config section not found' "log translations updated"
assert_not_contains "$TEXT" 'vnt2_web' "log translations have no vnt2_web strings"

echo "----------------------------------------"
echo "checks passed: ${checks}, failures: ${failures}"
if [ "$failures" -gt 0 ]; then
	exit 1
fi
echo "controller-config: OK"

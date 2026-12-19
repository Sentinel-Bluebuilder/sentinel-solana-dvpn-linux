#!/bin/bash
# ─── Live check on a throwaway machine: set up the service, connect to public devnet servers, disconnect ───
# Needs the installed app and DVPN_TEST_KEY (a devnet test wallet, no real value). Never prints the key.
set -uo pipefail
export MSYS_NO_PATHCONV=1
WIN=0; [ "${OS:-}" = Windows_NT ] && WIN=1
CLI=devnet-dvpn; [ $WIN = 1 ] && CLI="/c/Program Files/Devnet dVPN/bin/devnet-dvpn.cmd"
KEY="$RUNNER_TEMP/test-key.json"; fail=0
[ -n "${DVPN_TEST_KEY:-}" ] || { echo 'no DVPN_TEST_KEY'; exit 1; }
(umask 077; printf '%s' "$DVPN_TEST_KEY" > "$KEY"); unset DVPN_TEST_KEY
[ $WIN = 1 ] && icacls "$KEY" /inheritance:r /grant:r "$USERNAME:F" >/dev/null
export DVPN_KEYFILE="$KEY"
dv() { "$CLI" "$@" --json 2>&1; }
row() { if [ "$1" = 0 ]; then echo "PASS $2"; else echo "FAIL $2: $(echo "$out" | tail -c 700)"; fail=1; fi; }
# After a failed check: is the session still there, and what do the app log (secrets removed) and the service say?
svclog() {
  if [ $WIN = 1 ]; then find /c/ProgramData/sentinel-dvpn -maxdepth 3 -name daemon.log -exec tail -n 70 {} + 2>&1
  else sudo journalctl _COMM=sentinel-dvpnd --since '-5 min' -n 60 --no-pager -o cat; fi
}
why() { echo "::group::why"; dv agent status | tail -c 1500; echo; "$CLI" logs --lines 60 2>&1 | cut -c1-400; svclog | cut -c1-700; echo "::endgroup::"; }
ip() { curl -s -m 20 https://api.ipify.org; }
cleanup() { dv agent down --yes >/dev/null; sleep 7; dv device revoke --yes >/dev/null && echo 'device permission removed'; dv daemon restore-network >/dev/null; rm -f "$KEY"; }
trap cleanup EXIT
home=$(ip); echo "home address read: ${home:+yes}"
out=$(dv daemon init --yes); row $? 'device key created'
out=$(dv device setup --allowance 600 --yes); row $? 'device set up on chain'; sleep 7
out=$(dv daemon install --yes); row $? 'service installed and started'
out=$(dv daemon doctor); echo "$out" | grep -Eo '"(status|level|result)" *: *"fail"[^}]*' | head -5
if [ $WIN = 1 ]; then icacls 'C:\ProgramData\sentinel-dvpn'; else sudo ls -ld /var/lib/sentinel-dvpn; fi
# The drivers a stock machine lacks, the way the app tells the user to add them.
out=$(dv daemon repair-drivers --yes); row $? 'VPN drivers installed'
# A new data folder with another wallet: the answer is "switch from the service's wallet", never a missing device.
# Only asks (no --yes): nothing is switched or paid.
other="$RUNNER_TEMP/other-data"; mkdir -p "$other"; okey="$RUNNER_TEMP/other-key.json"
wallet2() { DVPN_DATA_DIR="$other" DVPN_KEYFILE="$okey" "$CLI" "$@" --json 2>&1; }
(unset DVPN_KEYFILE; DVPN_DATA_DIR="$other" "$CLI" wallet create --keyfile "$okey" --yes --json >/dev/null 2>&1)
out=$(wallet2 device switch); echo "$out" | grep -q '"needsConfirm":true'; row $? 'second wallet: device switch offers the switch'
out=$(wallet2 device setup --yes); echo "$out" | grep -q 'wallet-switch-needed'; row $? 'second wallet: device setup names the switch'
rm -f "$okey"
# One protocol on one server. Returns 2 when the server dropped the connection and the app said so (then another server is
# tried); anything else that is wrong is a FAIL.
one() { # one <protocol> [server]
  local p=$1 to=() rc e how path st try; [ -z "${2:-}" ] || to=(--node "$2")
  out=$(dv agent up --protocol $p ${to[@]+"${to[@]}"} --max-price 60 --yes); rc=$?
  if echo "$out" | grep -q '"code":"no-nodes"'; then echo "SKIP $p: not tested, no public devnet server offers it right now"; return 0; fi
  used=$(echo "$out" | grep -Eo '"node":"[1-9A-HJ-NP-Za-km-z]+' | head -1 | cut -d'"' -f4); echo "NOTE $p: server ${used:-none}"
  row $rc "$p: connected"; [ $rc = 0 ] || return 0
  # Whole computer: every program leaves from the server. Proxy mode (V2Ray/Xray on Linux): what uses the proxy does.
  path=direct; how='all traffic'; echo "$out" | grep -q '"wholeDevice":false' && { path=viaSocks; how='traffic through the proxy'; }
  # No answer is asked again (the address service is public); an address, also the wrong one, is final.
  for try in 1 2 3; do
    out=$(dv quality ip); e=$(echo "$out" | grep -Eo "\"$path\":\{\"ip\":\"[0-9.]+" | grep -Eo '[0-9.]+$')
    [ -n "$e" ] && break; echo "NOTE $p: address check $try got no answer"; sleep 8
  done
  rc=0; [ -n "$e" ] && [ "$e" != "$home" ] || rc=1
  if [ $rc = 1 ]; then
    st=$(dv agent status)
    if echo "$st" | grep -q '"connected":false'; then echo "NOTE $p: server $used dropped the connection; agent status says it is not connected"; why; rc=2; fi
  fi
  [ $rc = 2 ] || { row $rc "$p: $how leaves from the server, not from this machine"; [ $rc = 0 ] || why; }
  sleep 7; out=$(dv agent down --yes); row $? "$p: disconnected"
  return $rc
}
# PROTOCOLS may name a server: v2ray@<server address>.
for want in ${PROTOCOLS:-wireguard amneziawg openvpn hysteria2 v2ray xray}; do
  p=${want%%@*}; n=''; [ "$p" = "$want" ] || n=${want#*@}
  one $p $n; got=$?; sleep 10
  if [ $got = 2 ]; then
    bad=$used; n=$(dv nodes list --online --protocol $p --sort price | grep -Eo '"address":"[1-9A-HJ-NP-Za-km-z]+' | cut -d'"' -f4 | grep -vx "$bad" | head -1)
    out="server $bad dropped the connection and no other server offers $p"; [ -n "$n" ]; row $? "$p: another server to try"
    if [ -n "$n" ]; then one $p $n; [ $? != 2 ]; rc=$?; out="two servers dropped the connection: $bad, $n"; row $rc "$p: the second server holds"; sleep 10; fi
  fi
done
# Kill switch: while a session runs, the service is killed. From then on this machine's own address must never show.
if [ "${KILL_SWITCH:-1}" = 1 ]; then
  out=$(dv daemon set --kill-switch on --allow-remote-lockout --yes); row $? 'kill switch: turned on'; sleep 5
  out=$(dv agent up --protocol wireguard --max-price 60 --yes); rc=$?; row $rc 'kill switch: connected'
  if [ $rc = 0 ]; then
    if [ $WIN = 1 ]; then taskkill /F /IM sentinel-dvpnd.exe >/dev/null; else sudo pkill -9 -x sentinel-dvpnd; fi; killed=$?
    # The tunnel goes too, so only the block stands between a program and the open internet.
    if [ $WIN = 1 ]; then powershell -NoProfile -Command "Get-Service 'WireGuardTunnel*' | Stop-Service -Force" >/dev/null 2>&1
    else for i in $(sudo wg show interfaces 2>/dev/null); do sudo ip link del "$i"; done; fi
    leak=0; through=0; held=0
    for i in $(seq 12); do a=$(curl -s -m 4 https://api.ipify.org); if [ -z "$a" ]; then held=$((held+1)); elif [ "$a" = "$home" ]; then leak=$((leak+1)); else through=$((through+1)); fi; sleep 1; done
    out="killed=$killed blocked=$held vpn=$through leaked=$leak"; echo "$out"; [ $killed = 0 ] && [ $leak = 0 ] && [ $held -gt 0 ]; row $? 'kill switch: service killed, the real address never shows'
  fi
  dv daemon restore-network --yes >/dev/null; sleep 5; dv agent down --yes >/dev/null; sleep 7
  out=$(dv daemon set --kill-switch off --yes); row $? 'kill switch: turned off'; dv daemon restore-network --yes >/dev/null; sleep 5
fi
# A real switch to another wallet in a new data folder: follow the printed command, connect, and give the rest back.
if [ "${SWITCH:-1}" = 1 ]; then
  me=$(dv agent status | grep -Eo '"address":"[^"]+' | head -1 | cut -d'"' -f4); rm -rf "$other"; mkdir -p "$other"
  (unset DVPN_KEYFILE; DVPN_DATA_DIR="$other" "$CLI" wallet create --keyfile "$okey" --yes --json >/dev/null 2>&1)
  w2=$(wallet2 agent status | grep -Eo '"address":"[^"]+' | head -1 | cut -d'"' -f4)
  dv wallet send --to "$w2" --sol 0.1 --yes >/dev/null; sleep 7; dv wallet send --to "$w2" --tdvpn 130 --yes >/dev/null; sleep 7
  out=$(wallet2 device switch --yes); rc=$?; row $rc 'second wallet: the computer is switched to it'; sleep 10
  if [ $rc = 0 ]; then
    out=$(wallet2 agent up --max-price 60 --yes); row $? 'second wallet: connected, paid by it'; sleep 7; wallet2 agent down --yes >/dev/null; sleep 7
    out=$(dv device switch --yes); row $? 'first wallet: switched back'; sleep 10
    out=$(dv agent up --max-price 60 --yes); row $? 'first wallet: connected again'; sleep 7; dv agent down --yes >/dev/null; sleep 7
  fi
  left=$(wallet2 agent status | grep -Eo '"tdvpn":"[0-9.]+' | head -1 | cut -d'"' -f4)
  [ -n "$left" ] && [ "$left" != 0 ] && wallet2 wallet send --to "$me" --tdvpn "$left" --yes >/dev/null
  rm -f "$okey"
fi
now=$(ip); out="$now"; [ "$now" = "$home" ]; row $? 'internet is back to normal afterwards'
exit $fail

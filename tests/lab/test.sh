#!/bin/bash
# 배포된 랩에 대한 종단 간 테스트. (lab.sh up && lab.sh deploy 이후 실행)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); work=$here/.work
VIP=172.30.0.30; ISI=172.30.0.50; ADMINPW=LabAdminPass-1234; USERPW="Bastion-$(date +%s)-Pw"
pass=0; fail=0
ok()   { echo "PASS  $1"; pass=$((pass+1)); }
bad()  { echo "FAIL  $1"; [[ -n ${2:-} ]] && sed 's/^/      | /' <<<"$2" | tail -12; fail=$((fail+1)); }
has()  { if grep -qE -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "$2"; fi; }
hasnt(){ if grep -qE -- "$3" <<<"$2"; then bad "$1" "$2"; else ok "$1"; fi; }
dx()   { docker exec "mfalab-$1" "${@:2}"; }

# TOTP 는 한 번 쓴 시각 이전 코드를 모두 거부한다. 기다리지 않도록 허용 창(5분) 안의 다음 코드를 차례로 쓴다.
declare -A secret step
code() { # 사용자 -> 전역 OTP 에 새 코드
  local now=$(( $(date +%s) / 30 )); local s=${step[$1]:-0}
  (( s < now )) && s=$now || s=$((s+1)); step[$1]=$s
  # 허용 창은 10단계. 너무 앞서가면 정상 코드도 거부되므로 따라잡을 때까지 기다린다
  while (( s > $(date +%s) / 30 + 8 )); do sleep 2; done
  OTP=$(docker exec mfalab-client oathtool --totp -b -N "@$((s*30))" "${secret[$1]}")
}

# OpenSSH 9.8+ 는 인증 실패가 잦은 IP 를 잠시 차단한다(PerSourcePenalties). 거부 테스트가 이 차단
# 때문에 통과하거나, 정상 로그인이 실패하지 않도록 인증 단계 전에 끊기면 풀릴 때까지 다시 시도한다.
penalized() { grep -qE 'Connection (closed|reset) by 172.30.0.30|kex_exchange' <<<"$1" && ! grep -qE 'Factor:|[Pp]assword:|Permission denied' <<<"$1"; }
unpenalized() { # 명령...
  local o t=$(( $(date +%s) + 100 ))
  while o=$("$@" 2>&1); penalized "$o" && (( $(date +%s) < t )); do sleep 4; done
  printf '%s\n' "$o"
}
# 인증 단계까지 가서 거부됐는지 확인한다. 접속 자체가 안 된 것은 통과로 치지 않는다.
denied() {
  if grep -qE '^LOGIN-OK|EXPECT-TIMEOUT' <<<"$2" || ! grep -qE 'Permission denied|Factor:' <<<"$2"; then bad "$1" "$2"; else ok "$1"; fi
}

# login <컨테이너> <사용자> <비밀번호> <OTP> <원격 명령> [ssh 옵션...]
login() { unpenalized login_once "$@"; }
login_once() {
  local c=$1 u=$2 p=$3 o=$4 cmd=$5; shift 5
  docker exec -i -e P="$p" -e O="$o" -e O2="${OTP2:-}" -e NP="$USERPW" "mfalab-$c" timeout 70 expect -f - -- "$u" "$cmd" "$@" <<'X'
set timeout 60
set n 0
set u [lindex $argv 0]; set cmd [lindex $argv 1]; set opts [lrange $argv 2 end]
eval spawn -noecho ssh -tt -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o NumberOfPasswordPrompts=1 $opts [list $u@172.30.0.30 $cmd]
expect {
  -nocase -re {(current password|first factor)[^\n]*: ?$} { send "$env(P)\r"; exp_continue }
  -nocase -re {second factor[^\n]*: ?$} { if {$n == 0} { send "$env(O)\r" } else { send "$env(O2)\r" }; incr n; exp_continue }
  -nocase -re {(retype|reenter|new) [^\n]*password[^\n]*: ?$} { send "$env(NP)\r"; exp_continue }
  -nocase -re {password[^\n]*: ?$} { send "$env(P)\r"; exp_continue }
  timeout { puts "EXPECT-TIMEOUT"; exit 9 }
  eof
}
X
}
KEY="-i /root/user_key"

# 거부 테스트가 "계정 잠금" 때문에 통과하는 일이 없도록 매번 잠금을 푼다
ipa1()   { dx ipa1 bash -c "klist -s || echo $ADMINPW | kinit admin >/dev/null; $1"; }
unlock() { ipa1 "ipa user-unlock $1 >/dev/null"; }

issue() { # 사용자: 토큰 발급 후 임시 비밀번호/시크릿을 변수에
  local out; out=$(docker exec -i mfalab-ipa1 bastion-otp-issue "$1" <<<"$ADMINPW" 2>&1)
  TMPPW=$(sed -n 's/^ *Random password: //p' <<<"$out")
  secret[$1]=$(sed -n 's/.*secret=\([A-Z2-7]*\).*/\1/p' <<<"$out" | head -1)
  [[ -n $TMPPW && -n ${secret[$1]} ]] || { bad "$1 OTP 발급" "$out"; return 1; }
  # 새 비밀번호와 토큰이 세 IPA 에 모두 복제될 때까지 (IPA 장애 직후에는 복제 재개가 늦다)
  local n t=$(( $(date +%s) + 90 )) d='dc=infra,dc=example,dc=com'
  while (( $(date +%s) < t )); do
    (( $(for n in 1 2 3; do
      dx ipa$n ldapsearch -Q -LLL -Y EXTERNAL -H ldapi://%2Frun%2Fslapd-INFRA-EXAMPLE-COM.socket -b $d "(|(ipatokenowner=uid=$1,cn=users,cn=accounts,$d)(uid=$1))" ipatokenuniqueid krblastpwdchange 2>/dev/null | grep -iE '^(ipatokenuniqueid|krblastpwdchange)' | sort | md5sum
    done | sort -u | wc -l) == 1 )) && break
    sleep 2
  done
  ok "$1 OTP 발급"
}

setup() {
  # Isilon 쪽 차단(OneFS 방화벽/스위치 ACL)을 흉내 낸다
  docker exec -i mfalab-isilon nft -f - <<'X'
table inet isi
delete table inet isi
table inet isi {
  chain input {
    type filter hook input priority 0; policy accept;
    ct state established accept
    tcp dport { 22, 8080 } ip saddr != { 172.30.0.21, 172.30.0.22, 172.30.0.23 } drop
  }
}
X
  dx client rm -f /root/.ssh/known_hosts
  issue hong || exit 1
  # 비밀번호 변경 단계에서는 다음 OTP 를 요구한다
  code hong; local o1=$OTP; code hong
  out=$(OTP2=$OTP login client hong "$TMPPW" "$o1" 'echo LOGIN-OK' $KEY)
  # 만료된 임시 비밀번호 변경 후 다시 로그인
  code hong; out2=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname; echo $SSH_CONNECTION' $KEY)
  has "최초 비밀번호 변경 후 키+비밀번호+OTP 로그인" "$out"$'\n---\n'"$out2" '^LOGIN-OK'
  grep -q '^LOGIN-OK' <<<"$out2" || { bad "기본 로그인이 안 되어 중단"; exit 1; }
  has "bastion 이 실제 클라이언트 IP 를 인식" "$out2" '172\.30\.0\.201 [0-9]+ 172\.30\.0\.2[123] 2222'
}

t_auth() {
  unlock hong
  out=$(login client hong "$USERPW" 000000 'echo LOGIN-OK' $KEY);     denied "틀린 OTP 거부" "$out"
  out=$(login client hong "$USERPW" "" 'echo LOGIN-OK' $KEY);         denied "OTP 없이 비밀번호만 거부" "$out"
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' -o PubkeyAuthentication=no); denied "공개키 없이 거부" "$out"
  code hong; local used=$OTP; unlock hong
  out=$(login client hong "$USERPW" "$used" 'echo LOGIN-OK' $KEY);    has "정상 로그인" "$out" '^LOGIN-OK'
  out=$(login client hong "$USERPW" "$used" 'echo LOGIN-OK' $KEY);    denied "사용한 OTP 재사용 거부" "$out"
  # 같은 OTP 를 다른 IPA 서버에 재사용. 사용 기록은 비동기로 복제되며(실측 0.3초 안팎, 드물게 1초 초과)
  # 그 사이에는 FreeIPA 구조상 막을 수 없으므로 3초 뒤를 기준으로 본다.
  code hong; unlock hong
  local bind='ldapwhoami -x -H ldap://HOST -ZZ -D uid=hong,cn=users,cn=accounts,dc=infra,dc=example,dc=com -w PW 2>&1'
  bind=${bind/PW/$USERPW$OTP}
  has   "(대조) ipa1 에 비밀번호+OTP LDAP 인증" "$(dx ipa1 bash -c "${bind/HOST/ipa1.infra.example.com}")" 'dn: uid=hong'
  sleep 3
  hasnt "같은 OTP 를 3초 뒤 ipa2 에서 재사용 거부" "$(dx ipa1 bash -c "${bind/HOST/ipa2.infra.example.com}")" 'dn: uid=hong|contact'
  has   "LDAP 도 OTP 없이는 거부 (EnforceLDAPOTP)" "$(dx ipa1 bash -c "${bind/HOST/ipa1.infra.example.com}" | sed 's/x^//'; dx ipa1 ldapwhoami -x -H ldap://ipa1.infra.example.com -ZZ -D uid=hong,cn=users,cn=accounts,dc=infra,dc=example,dc=com -w "$USERPW" 2>&1)" 'Invalid credentials'
  ipa1 "echo -e '$USERPW\n$USERPW' | ipa passwd nokim >/dev/null; ipa user-mod nokim --password-expiration=$(date -u -d +30days +%Y%m%d%H%M%SZ) >/dev/null"
  # 대조군: 비밀번호 자체는 맞다는 것을 확인해야 거부가 의미 있다
  ipa1 "ipa user-mod nokim --user-auth-type=password >/dev/null; echo '$USERPW' | KRB5CCNAME=MEMORY: kinit nokim >/dev/null 2>&1 && echo PWOK; ipa user-mod nokim --user-auth-type=otp >/dev/null" | grep -q PWOK && ok "(대조) nokim 비밀번호 유효" || bad "(대조) nokim 비밀번호 유효"
  out=$(ipa1 "ipa user-mod nokim --user-auth-type=password >/dev/null"; login client nokim "$USERPW" "" 'echo LOGIN-OK' $KEY; ipa1 "ipa user-mod nokim --user-auth-type=otp >/dev/null")
  denied "사용자 인증 방식이 password 로 바뀌어도 bastion 은 거부 (indicator)" "$out"
  out=$(login client nokim "$USERPW" "" 'echo LOGIN-OK' $KEY);        denied "토큰 미발급 사용자는 비밀번호로 거부" "$out"
  out=$(login client admin "$ADMINPW" "" 'echo LOGIN-OK' $KEY);       denied "IPA admin 로그인 거부" "$out"
  docker cp -q "$work/ansible_key" mfalab-client:/root/ansible_key; dx client chown root:root /root/ansible_key
  out=$(unpenalized dx client ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i /root/ansible_key ansible@$VIP 'echo LOGIN-OK' 2>&1)
  denied "관리용(ansible) 키로 VIP 로그인 거부" "$out"
}

t_net() {
  local n
  out=$(dx badclient timeout 4 nc -zv -w3 $VIP 22 2>&1);              hasnt "허용되지 않은 IP 는 VIP 접속 불가" "$out" 'succeeded'
  out=$(dx badclient timeout 4 nc -zv -w3 172.30.0.21 2222 2>&1);     hasnt "허용되지 않은 IP 는 bastion 직접 접속 불가" "$out" 'succeeded'
  out=$(dx client timeout 4 nc -zv -w3 172.30.0.21 22 2>&1);          hasnt "클라이언트가 관리 포트(22) 직접 접속 불가" "$out" 'succeeded'
  out=$(dx client timeout 4 nc -zv -w3 $ISI 22 2>&1);                 hasnt "클라이언트의 Isilon 직접 접속 불가" "$out" 'succeeded'
# 수신 포트를 열고 다른 노드에서는 접속되는지 함께 본다. bastion 의 방화벽은 reject 라 "refused" 가 나온다
  docker exec -d mfalab-client timeout 20 nc -lk 9999; sleep 1
  has   "(대조) 다른 노드에서는 같은 목적지로 접속" "$(dx isilon timeout 4 nc -zv -w3 172.30.0.201 9999 2>&1)" 'succeeded'
  hasnt "bastion 에서 임의 목적지로 나갈 수 없음" "$(for n in 1 2 3; do dx bastion$n timeout 4 nc -zv -w3 172.30.0.201 9999 2>&1; done)" 'succeeded|Connected'
}

t_isilon() {
  code hong
  out=$(login client hong "$USERPW" "$OTP" 'which nc; nc -zv -w3 172.30.0.50 22; ssh -v -o BatchMode=yes root@isilon-1 true; echo MARK-$((40+2))' $KEY)
  has "bastion 에서 Isilon SSH 도달" "$out" '22 port .*succeeded|Connected to 172.30.0.50:22'
  has "Isilon 호스트 키 검증 통과" "$out" "Host '172.30.0.50' is known and matches"
  sleep 2
  has "세션 화면이 중앙 로그에 기록" "$(dx siem grep -a tlog /var/log/siem.log | tail -20)" 'MARK-42'
  code hong
  out=$(unpenalized forward_once)
  has "WebUI 포트포워딩 동작" "$out" 'WEB:isilon-webui'
  has "Isilon SSH 로의 터널(녹화 우회) 차단" "$(sed 's/^SSHFWD:[[:space:]]*$/BLOCKED/' <<<"$out" | tr -d '\r')" '^BLOCKED|administratively prohibited'
}
forward_once() {
  docker exec -i -e P="$USERPW" -e O="$OTP" mfalab-client timeout 30 expect -f - <<'X'
set timeout 15
spawn -noecho ssh -N -i /root/user_key -L 18080:isilon-1:8080 -L 12222:isilon-1:22 hong@172.30.0.30
expect -nocase -re {first factor[^\n]*: ?$} { send "$env(P)\r" }
expect -nocase -re {second factor[^\n]*: ?$} { send "$env(O)\r" }
sleep 3
catch { exec curl -s -m 5 http://127.0.0.1:18080/ } w
puts "WEB:$w"
catch { exec sh -c "timeout 4 nc -w3 127.0.0.1 12222 </dev/null | head -c 20" } r
puts "SSHFWD:$r"
X
}

t_ha() {
  local m b svc
  m=$(for l in l4a l4b; do dx $l ip -4 addr show | grep -q "$VIP/" && echo $l; done)
  has "VIP 는 정확히 한 L4 에만 존재" "$m" '^l4[ab]$'; [[ $(wc -l <<<"$m") == 1 ]] || bad "VIP 중복" "$m"
  docker pause "mfalab-$m" >/dev/null; sleep 6
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname' $KEY); has "L4 1대 장애 시 로그인" "$out" '^LOGIN-OK'
  docker unpause "mfalab-$m" >/dev/null; sleep 4
  m=$(for l in l4a l4b; do dx $l ip -4 addr show | grep -q "$VIP/" && echo $l; done)
  [[ $(wc -w <<<"$m") == 1 ]] && ok "L4 복구 후 VIP 단일" || bad "L4 복구 후 VIP 단일" "$m"
  b=$(grep -oE 'bastion[123]' <<<"$out" | head -1)
  svc=$(dx "$b" sh -c "systemctl cat sshd >/dev/null 2>&1 && echo sshd || echo ssh")
  dx "$b" systemctl stop "$svc"; sleep 9
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname' $KEY)
  dx "$b" systemctl start "$svc"
  has "담당 bastion($b) 장애 시 다른 bastion 으로 로그인" "$out" '^LOGIN-OK'; hasnt "다른 노드로 이동" "$out" "^$b"
}

# IPA 한 대가 죽는 두 가지 방식: 응답 없이 멈춤(hang), 네트워크 단절(cut)
t_ipa() {
  local b n mode t0
  for n in ${IPA_ONLY:-1 2 3}; do for mode in hang cut; do
    if [[ $mode == hang ]]; then docker pause "mfalab-ipa$n" >/dev/null; else docker network disconnect mfalab "mfalab-ipa$n"; fi
    code hong; t0=$(date +%s); out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname' $KEY)
    if [[ $mode == hang ]]; then docker unpause "mfalab-ipa$n" >/dev/null; else docker network connect --ip "172.30.0.1$n" mfalab "mfalab-ipa$n"; fi
    has "ipa$n 장애($mode) 시 로그인 [$(( $(date +%s)-t0 ))초]" "$out" '^LOGIN-OK'
  done; done
}

# 방화벽이 KDC 로 가는 UDP 를 막는 망에서도 TCP 로 로그인돼야 한다
t_noudp() {
  local n
  for n in 1 2 3; do dx bastion$n nft 'add table inet noudp; add chain inet noudp out { type filter hook output priority -10; }; add rule inet noudp out udp dport 88 counter drop'; done
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); has "KDC UDP 차단 시 TCP 로 로그인" "$out" '^LOGIN-OK'
  has "(대조) UDP 가 실제로 버려짐" "$(for n in 1 2 3; do dx bastion$n nft list table inet noudp; done)" 'packets [1-9]'
  for n in 1 2 3; do dx bastion$n nft delete table inet noudp; done
}

# IPA 전부 장애: 캐시로 통과시키지 않고 거부해야 하며, 복구되면 곧 정상화돼야 한다
t_outage() {
  local n t0
  for n in 1 2 3; do docker network disconnect mfalab "mfalab-ipa$n"; done
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); denied "IPA 전체 장애 시 올바른 OTP 도 거부" "$out"
  out=$(login client hong "$USERPW" "" 'echo LOGIN-OK' $KEY); denied "IPA 전체 장애 시 비밀번호만으로 거부" "$out"
  sleep 40
  for n in 1 2 3; do docker network connect --ip "172.30.0.1$n" mfalab "mfalab-ipa$n"; done; t0=$(date +%s)
  while (( $(date +%s) - t0 < 60 )); do
    sleep 5; unlock hong; code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); grep -q '^LOGIN-OK' <<<"$out" && break
  done
  has "IPA 복구 후 로그인 정상화 [$(( $(date +%s)-t0 ))초]" "$out" '^LOGIN-OK'
}

# 퇴사 처리: 이미 토큰이 있는 사용자를 state: absent 로 바꾸면 곧바로 막혀야 한다
t_leaver() {
  local u=leaver
  (cd "$here/../.." && ansible-playbook -i "$work/hosts.yml" playbooks/users.yml >/dev/null 2>&1) || bad "users.yml 실행"
  issue $u || return
  code $u; local o1=$OTP; code $u
  OTP2=$OTP login client $u "$TMPPW" "$o1" 'echo LOGIN-OK' $KEY >/dev/null
  code $u; out=$(login client $u "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); has "(대조) 퇴사 전 로그인" "$out" '^LOGIN-OK'
  (cd "$here/../.." && ansible-playbook -i "$work/hosts.yml" playbooks/users.yml -e leaver_gone=true >/dev/null 2>&1) || bad "users.yml (absent) 실행"
  sleep 6
  code $u; out=$(login client $u "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); denied "퇴사 처리 직후 로그인 거부" "$out"
}

# bastion 과 L4 를 모두 재부팅해도 손대지 않고 복구돼야 한다
t_reboot() {
  local h
  # docker 는 재시작할 때 /etc/hosts 를 초기화한다. 실제 서버에는 없는 일이므로 되돌려 준다.
  for h in bastion1 bastion2 bastion3 l4a l4b; do dx $h cat /etc/hosts > "$work/hosts.$h"; done
  docker restart -t 10 mfalab-bastion{1,2,3} mfalab-l4{a,b} >/dev/null
  for h in bastion1 bastion2 bastion3 l4a l4b; do docker exec -i mfalab-$h tee /etc/hosts < "$work/hosts.$h" >/dev/null; done
  sleep 22
  for h in bastion1 bastion2 bastion3 l4a l4b; do
    has "$h 재부팅 후 방화벽 적용" "$(dx $h nft list table inet infra_mfa 2>&1)" 'policy drop'
  done
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); has "전체 재부팅 후 로그인" "$out" '^LOGIN-OK'
}

setup
[[ $# -gt 0 ]] || set -- t_net t_auth t_isilon t_ha t_ipa t_noudp t_outage t_leaver t_reboot
for t in "$@"; do echo "== $t"; $t; done
echo; echo "통과 $pass, 실패 $fail"; exit $((fail>0))

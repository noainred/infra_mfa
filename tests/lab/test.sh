#!/bin/bash
# 배포된 랩에 대한 종단 간 테스트. (lab.sh up && lab.sh deploy 이후 실행)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd); work=$here/.work
VIP=172.30.0.30; ISI=172.30.0.50; ADMINPW=LabAdminPass-1234; USERPW='Bastion-Pass-99'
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
  OTP=$(docker exec mfalab-client oathtool --totp -b -N "@$((s*30))" "${secret[$1]}")
}

# login <컨테이너> <사용자> <비밀번호> <OTP> <원격 명령> [ssh 옵션...]
login() {
  local c=$1 u=$2 p=$3 o=$4 cmd=$5; shift 5
  docker exec -i -e P="$p" -e O="$o" -e NP="$USERPW" "mfalab-$c" timeout 40 expect -f - -- "$u" "$cmd" "$@" <<'X'
set timeout 25
set u [lindex $argv 0]; set cmd [lindex $argv 1]; set opts [lrange $argv 2 end]
eval spawn -noecho ssh -tt -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o NumberOfPasswordPrompts=1 $opts [list $u@172.30.0.30 $cmd]
expect {
  -nocase -re {(current password|first factor)[^\n]*: ?$} { send "$env(P)\r"; exp_continue }
  -nocase -re {second factor[^\n]*: ?$} { send "$env(O)\r"; exp_continue }
  -nocase -re {(retype|reenter|new) [^\n]*password[^\n]*: ?$} { send "$env(NP)\r"; exp_continue }
  -nocase -re {password[^\n]*: ?$} { send "$env(P)\r"; exp_continue }
  timeout { puts "EXPECT-TIMEOUT"; exit 9 }
  eof
}
X
}
KEY="-i /root/user_key"

issue() { # 사용자: 토큰 발급 후 임시 비밀번호/시크릿을 변수에
  local out; out=$(docker exec -i mfalab-ipa1 bastion-otp-issue "$1" <<<"$ADMINPW" 2>&1)
  TMPPW=$(sed -n 's/^ *Random password: //p' <<<"$out")
  secret[$1]=$(sed -n 's/.*secret=\([A-Z2-7]*\).*/\1/p' <<<"$out" | head -1)
  [[ -n $TMPPW && -n ${secret[$1]} ]] || { bad "$1 OTP 발급" "$out"; return 1; }
  ok "$1 OTP 발급"
}

setup() {
  # Isilon 쪽 차단(OneFS 방화벽/스위치 ACL)을 흉내 낸다
  docker exec -i mfalab-isilon nft -f - <<'X'
table inet isi
delete table inet isi
table inet isi { chain input { type filter hook input priority 0; policy accept;
  ct state established accept
  tcp dport { 22, 8080 } ip saddr != { 172.30.0.21, 172.30.0.22, 172.30.0.23 } drop } }
X
  dx client rm -f /root/.ssh/known_hosts
  issue hong || exit 1
  code hong; out=$(login client hong "$TMPPW" "$OTP" 'echo LOGIN-OK' $KEY)
  # 만료된 임시 비밀번호 변경 후 다시 로그인
  code hong; out2=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname; echo $SSH_CONNECTION' $KEY)
  has "최초 비밀번호 변경 후 키+비밀번호+OTP 로그인" "$out"$'\n---\n'"$out2" '^LOGIN-OK'
  has "bastion 이 실제 클라이언트 IP 를 인식" "$out2" '172\.30\.0\.201 [0-9]+ 172\.30\.0\.2[123] 2222'
}

t_auth() {
  out=$(login client hong "$USERPW" 000000 'echo LOGIN-OK' $KEY);     hasnt "틀린 OTP 거부" "$out" '^LOGIN-OK|EXPECT-TIMEOUT'
  out=$(login client hong "$USERPW" "" 'echo LOGIN-OK' $KEY);         hasnt "OTP 없이 비밀번호만 거부" "$out" '^LOGIN-OK|EXPECT-TIMEOUT'
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' -o PubkeyAuthentication=no); hasnt "공개키 없이 거부" "$out" '^LOGIN-OK|EXPECT-TIMEOUT'
  code hong; local used=$OTP
  out=$(login client hong "$USERPW" "$used" 'echo LOGIN-OK' $KEY);    has "정상 로그인" "$out" '^LOGIN-OK'
  out=$(login client hong "$USERPW" "$used" 'echo LOGIN-OK' $KEY);    hasnt "사용한 OTP 재사용 거부" "$out" '^LOGIN-OK|EXPECT-TIMEOUT'
  dx ipa1 bash -c "echo $ADMINPW | kinit admin >/dev/null; ipa user-unlock hong >/dev/null; echo -e '$USERPW\n$USERPW' | ipa passwd nokim >/dev/null; ipa user-mod nokim --password-expiration=20990101000000Z >/dev/null"
  out=$(login client nokim "$USERPW" "" 'echo LOGIN-OK' $KEY);        hasnt "토큰 미발급 사용자는 비밀번호로 거부" "$out" '^LOGIN-OK|EXPECT-TIMEOUT'
  out=$(login client admin "$ADMINPW" "" 'echo LOGIN-OK' $KEY);       hasnt "IPA admin 로그인 거부" "$out" '^LOGIN-OK|EXPECT-TIMEOUT'
  docker cp -q "$work/ansible_key" mfalab-client:/root/ansible_key; dx client chown root:root /root/ansible_key
  out=$(dx client ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -i /root/ansible_key ansible@$VIP 'echo LOGIN-OK' 2>&1)
  hasnt "관리용(ansible) 키로 VIP 로그인 거부" "$out" 'LOGIN-OK'
}

t_net() {
  out=$(dx badclient timeout 4 nc -zv -w3 $VIP 22 2>&1);              hasnt "허용되지 않은 IP 는 VIP 접속 불가" "$out" 'succeeded'
  out=$(dx badclient timeout 4 nc -zv -w3 172.30.0.21 2222 2>&1);     hasnt "허용되지 않은 IP 는 bastion 직접 접속 불가" "$out" 'succeeded'
  out=$(dx client timeout 4 nc -zv -w3 172.30.0.21 22 2>&1);          hasnt "클라이언트가 관리 포트(22) 직접 접속 불가" "$out" 'succeeded'
  out=$(dx client timeout 4 nc -zv -w3 $ISI 22 2>&1);                 hasnt "클라이언트의 Isilon 직접 접속 불가" "$out" 'succeeded'
  out=$(dx bastion1 timeout 4 nc -zv -w3 172.30.0.201 9999 2>&1);     hasnt "bastion 에서 임의 목적지로 나갈 수 없음" "$out" 'succeeded'
}

t_isilon() {
  code hong
  out=$(login client hong "$USERPW" "$OTP" 'which nc; nc -zv -w3 172.30.0.50 22; ssh -v -o BatchMode=yes root@isilon-1 true; echo MARK-$((40+2))' $KEY)
  has "bastion 에서 Isilon SSH 도달" "$out" '22 port .*succeeded'
  has "Isilon 호스트 키 검증 통과" "$out" "Host '172.30.0.50' is known and matches"
  sleep 2
  has "세션 화면이 중앙 로그에 기록" "$(dx siem grep -a tlog /var/log/siem.log | tail -20)" 'MARK-42'
  code hong
  docker exec -i -e P="$USERPW" -e O="$OTP" mfalab-client timeout 30 expect -f - >/tmp/fw.$$ 2>&1 <<'X'
set timeout 15
spawn -noecho ssh -N -i /root/user_key -L 18080:isilon-1:8080 -L 12222:isilon-1:22 hong@172.30.0.30
expect -nocase -re {first factor[^\n]*: ?$} { send "$env(P)\r" }
expect -nocase -re {second factor[^\n]*: ?$} { send "$env(O)\r" }
sleep 3
puts "WEB:[exec curl -s -m 5 http://127.0.0.1:18080/]"
catch { exec sh -c "timeout 4 nc -w3 127.0.0.1 12222 </dev/null | head -c 20" } r
puts "SSHFWD:$r"
X
  out=$(cat /tmp/fw.$$; rm -f /tmp/fw.$$)
  has "WebUI 포트포워딩 동작" "$out" 'WEB:isilon-webui'
  hasnt "Isilon SSH 로의 터널(녹화 우회) 차단" "$out" 'SSHFWD:SSH-2.0'
}

t_ha() {
  local m b
  m=$(for l in l4a l4b; do dx $l ip -4 addr show | grep -q "$VIP/" && echo $l; done)
  has "VIP 는 정확히 한 L4 에만 존재" "$m" '^l4[ab]$'; [[ $(wc -l <<<"$m") == 1 ]] || bad "VIP 중복" "$m"
  docker pause "mfalab-$m" >/dev/null; sleep 6
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname' $KEY); has "L4 1대 장애 시 로그인" "$out" '^LOGIN-OK'
  docker unpause "mfalab-$m" >/dev/null; sleep 4
  m=$(for l in l4a l4b; do dx $l ip -4 addr show | grep -q "$VIP/" && echo $l; done)
  [[ $(wc -w <<<"$m") == 1 ]] && ok "L4 복구 후 VIP 단일" || bad "L4 복구 후 VIP 단일" "$m"
  b=$(grep -oE 'bastion[123]' <<<"$out" | head -1)
  dx "$b" systemctl stop ssh; sleep 9
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK; hostname' $KEY)
  dx "$b" systemctl start ssh
  has "담당 bastion($b) 장애 시 다른 bastion 으로 로그인" "$out" '^LOGIN-OK'; hasnt "다른 노드로 이동" "$out" "^$b"
  docker pause mfalab-ipa1 >/dev/null
  code hong; out=$(login client hong "$USERPW" "$OTP" 'echo LOGIN-OK' $KEY); docker unpause mfalab-ipa1 >/dev/null
  has "ipa1 장애 시 로그인" "$out" '^LOGIN-OK'
}

setup
for t in ${*:-t_net t_auth t_isilon t_ha}; do echo "== $t"; $t; done
echo; echo "통과 $pass, 실패 $fail"; exit $((fail>0))

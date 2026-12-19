#!/usr/bin/env bash
#==============================================================================
# user_manager.sh - สคริปต์จัดการผู้ใช้และกลุ่มบน Linux
#
# ความสามารถ
#   1. เพิ่ม/ลบผู้ใช้ ทีละคน และทีละหลายคน (อ่านจากไฟล์) พร้อมสร้างรหัสผ่านอัตโนมัติ
#   2. เพิ่ม/ลบกลุ่มผู้ใช้
#   3. บันทึก username, fullname, password ลงไฟล์ข้อความ (สิทธิ์ 600)
#   4. ส่งอีเมล username/password ไปยังอีเมลที่ระบุในไฟล์ตั้งต้น
#
# รูปแบบไฟล์ตั้งต้น (CSV, 1 บรรทัดต่อ 1 ผู้ใช้, บรรทัดขึ้นต้นด้วย # คือคอมเมนต์)
#   username,fullname,email,groups
#   somchai,Somchai Jaidee,somchai@example.com,staff;developers
#   (groups ไม่บังคับ, ใช้ ; คั่นหลายกลุ่ม, กลุ่มที่ยังไม่มีจะถูกสร้างให้อัตโนมัติ)
#
# วิธีใช้   sudo ./user_manager.sh            # เมนูโต้ตอบ
#           sudo ./user_manager.sh help        # ดูคำสั่งทั้งหมด
#==============================================================================

set -u

#------------------------------ ค่าตั้งต้น (แก้ได้ หรือกำหนดผ่าน env) ------------
CRED_FILE="${CRED_FILE:-./user_credentials.txt}"   # ไฟล์เก็บ username,fullname,password
LOG_FILE="${LOG_FILE:-/var/log/user_manager.log}"  # ไฟล์ log (ไม่บันทึกรหัสผ่าน)
PASS_LENGTH="${PASS_LENGTH:-12}"                   # ความยาวรหัสผ่าน
DEFAULT_SHELL="${DEFAULT_SHELL:-/bin/bash}"
FORCE_CHANGE="${FORCE_CHANGE:-yes}"                # yes = บังคับเปลี่ยนรหัสผ่านเมื่อ login ครั้งแรก
SERVER_NAME="${SERVER_NAME:-$(hostname -f 2>/dev/null || hostname)}"
MAIL_FROM="${MAIL_FROM:-admin@${SERVER_NAME}}"
SEND_MAIL="${SEND_MAIL:-no}"                       # yes = ส่งเมลทันทีหลังสร้างผู้ใช้
ASSUME_YES="no"
OK=0
FAIL=0

#------------------------------ ฟังก์ชันช่วยเหลือ ------------------------------
log()  { printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2" >> "$LOG_FILE" 2>/dev/null; }
info() { printf '[INFO]  %s\n' "$*";            log INFO "$*"; }
warn() { printf '[WARN]  %s\n' "$*" >&2;        log WARN "$*"; }
err()  { printf '[ERROR] %s\n' "$*" >&2;        log ERROR "$*"; }

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "ต้องรันด้วยสิทธิ์ root (เช่น sudo $0 ...)"
        exit 1
    fi
}

trim() {
    local s="${1//$'\r'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

confirm() {
    [[ $ASSUME_YES == yes ]] && return 0
    local ans
    read -rp "$1 [y/N]: " ans
    [[ $ans =~ ^[Yy]$ ]]
}

valid_username() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
valid_email()    { [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; }

gen_password() {
    local len="${1:-$PASS_LENGTH}" pw
    while :; do
        pw=$(LC_ALL=C tr -dc 'A-Za-z0-9@#%+=_' </dev/urandom | head -c "$len")
        # ต้องมีตัวพิมพ์เล็ก พิมพ์ใหญ่ และตัวเลขครบ
        if [[ $pw =~ [a-z] && $pw =~ [A-Z] && $pw =~ [0-9] ]]; then
            printf '%s' "$pw"
            return
        fi
    done
}

#------------------------------ จัดการกลุ่ม ------------------------------------
add_group() {
    local grp="$1" gid="${2:-}"
    if [[ -z $grp ]]; then err "ไม่ได้ระบุชื่อกลุ่ม"; return 1; fi
    if getent group "$grp" >/dev/null; then
        warn "กลุ่ม '$grp' มีอยู่แล้ว"
        return 0
    fi
    if [[ -n $gid ]]; then
        groupadd -g "$gid" "$grp"
    else
        groupadd "$grp"
    fi || { err "สร้างกลุ่ม '$grp' ไม่สำเร็จ"; return 1; }
    info "สร้างกลุ่ม '$grp' สำเร็จ"
}

del_group() {
    local grp="$1"
    if ! getent group "$grp" >/dev/null; then
        warn "ไม่พบกลุ่ม '$grp'"
        return 1
    fi
    confirm "ยืนยันลบกลุ่ม '$grp'?" || { info "ยกเลิก"; return 1; }
    groupdel "$grp" && info "ลบกลุ่ม '$grp' สำเร็จ" \
        || { err "ลบกลุ่ม '$grp' ไม่สำเร็จ (อาจเป็น primary group ของผู้ใช้อยู่)"; return 1; }
}

#------------------------------ ไฟล์เก็บรหัสผ่าน -------------------------------
init_cred_file() {
    if [[ ! -f $CRED_FILE ]]; then
        ( umask 077; printf '# username,fullname,password\n' > "$CRED_FILE" )
    fi
    chmod 600 "$CRED_FILE"
}

save_credential() {            # username fullname password
    init_cred_file
    printf '%s,%s,%s\n' "$1" "$2" "$3" >> "$CRED_FILE"
}

remove_credential() {          # username
    [[ -f $CRED_FILE ]] || return 0
    local tmp
    tmp=$(mktemp) || return 1
    awk -F, -v u="$1" '$1!=u' "$CRED_FILE" > "$tmp" && cat "$tmp" > "$CRED_FILE"
    rm -f "$tmp"
}

lookup_password() {           # username -> พิมพ์รหัสผ่านล่าสุดของ user
    [[ -f $CRED_FILE ]] || return 1
    awk -F, -v u="$1" '$1==u {p=$3} END {if (p!="") print p; else exit 1}' "$CRED_FILE"
}

#------------------------------ ส่งอีเมล --------------------------------------
send_mail() {                 # to subject body
    local to="$1" subject="$2" body="$3"
    if command -v sendmail >/dev/null 2>&1; then
        {
            printf 'From: %s\nTo: %s\nSubject: %s\n' "$MAIL_FROM" "$to" "$subject"
            printf 'MIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' "$body"
        } | sendmail -t
    elif command -v mail >/dev/null 2>&1; then
        printf '%s\n' "$body" | mail -s "$subject" "$to"
    elif command -v mailx >/dev/null 2>&1; then
        printf '%s\n' "$body" | mailx -s "$subject" "$to"
    else
        err "ไม่พบโปรแกรมส่งเมล (sendmail/mail/mailx) - ติดตั้ง postfix หรือ mailutils ก่อน"
        return 1
    fi
}

send_credentials() {          # username fullname email password
    local user="$1" full="$2" to="$3" pass="$4" body note=""
    if ! valid_email "$to"; then
        warn "อีเมลของ '$user' ไม่ถูกต้อง: '$to' (ข้ามการส่ง)"
        return 1
    fi
    [[ $FORCE_CHANGE == yes ]] && note=$'\nหมายเหตุ: ระบบจะบังคับให้เปลี่ยนรหัสผ่านเมื่อเข้าสู่ระบบครั้งแรก'
    body="เรียน ${full}

บัญชีผู้ใช้ของท่านบนเซิร์ฟเวอร์ ${SERVER_NAME} ถูกสร้างเรียบร้อยแล้ว

  Username : ${user}
  Password : ${pass}
${note}
กรุณาเปลี่ยนรหัสผ่านทันที และห้ามเปิดเผยรหัสผ่านนี้แก่ผู้อื่น

ผู้ดูแลระบบ"
    if send_mail "$to" "Your account on ${SERVER_NAME}" "$body"; then
        info "ส่งเมลถึง $user <$to> แล้ว"
    else
        err "ส่งเมลถึง $user <$to> ไม่สำเร็จ"
        return 1
    fi
}

#------------------------------ เพิ่ม/ลบผู้ใช้ (ทีละคน) -------------------------
add_user() {                  # username fullname [email] [groups ; คั่น]
    local user="$1" full="${2:-}" email="${3:-}" groups="${4:-}" g pass
    local -a grp_list=() useradd_args=()

    if ! valid_username "$user"; then
        err "username '$user' ไม่ถูกต้อง (ใช้ a-z 0-9 _ - ขึ้นต้นด้วยตัวอักษรเล็กหรือ _, ไม่เกิน 32 ตัว)"
        return 1
    fi
    if id "$user" >/dev/null 2>&1; then
        warn "ผู้ใช้ '$user' มีอยู่แล้ว (ข้าม)"
        return 1
    fi
    [[ -z $full ]] && full="$user"

    if [[ -n $groups ]]; then
        IFS=';' read -ra grp_list <<< "$groups"
        local clean=()
        for g in "${grp_list[@]}"; do
            g=$(trim "$g")
            [[ -z $g ]] && continue
            add_group "$g" >/dev/null || return 1
            clean+=("$g")
        done
        if ((${#clean[@]})); then
            local joined
            joined=$(IFS=,; echo "${clean[*]}")
            useradd_args+=(-G "$joined")
        fi
    fi

    useradd -m -c "$full" -s "$DEFAULT_SHELL" "${useradd_args[@]}" "$user" \
        || { err "useradd '$user' ไม่สำเร็จ"; return 1; }

    pass=$(gen_password)
    if ! printf '%s:%s\n' "$user" "$pass" | chpasswd; then
        err "ตั้งรหัสผ่านให้ '$user' ไม่สำเร็จ - ย้อนกลับ"
        userdel -r "$user" >/dev/null 2>&1
        return 1
    fi
    [[ $FORCE_CHANGE == yes ]] && chage -d 0 "$user"

    save_credential "$user" "$full" "$pass"
    info "สร้างผู้ใช้ '$user' ($full) สำเร็จ -> บันทึกใน $CRED_FILE"

    if [[ $SEND_MAIL == yes && -n $email ]]; then
        send_credentials "$user" "$full" "$email" "$pass"
    fi
    return 0
}

del_user() {                  # username [yes=เก็บ home]
    local user="$1" keep_home="${2:-no}" uid
    if ! id "$user" >/dev/null 2>&1; then
        warn "ไม่พบผู้ใช้ '$user'"
        return 1
    fi
    uid=$(id -u "$user")
    if ((uid < 1000)); then
        err "ปฏิเสธการลบ '$user' (UID $uid เป็น system/root account)"
        return 1
    fi
    confirm "ยืนยันลบผู้ใช้ '$user'$([[ $keep_home == yes ]] || echo ' พร้อม home directory')?" \
        || { info "ยกเลิกการลบ '$user'"; return 1; }

    if [[ $keep_home == yes ]]; then
        userdel "$user"
    else
        userdel -r "$user"
    fi || { err "ลบ '$user' ไม่สำเร็จ (อาจกำลัง login/มี process อยู่)"; return 1; }

    remove_credential "$user"
    info "ลบผู้ใช้ '$user' สำเร็จ"
}

#------------------------------ อ่านไฟล์ทีละบรรทัด ------------------------------
# for_each_record <file> <callback>  ; callback รับ user full email groups
for_each_record() {
    local file="$1" fn="$2" line user full email groups
    OK=0; FAIL=0
    if [[ ! -r $file ]]; then
        err "อ่านไฟล์ '$file' ไม่ได้"
        return 1
    fi
    while IFS= read -r -u 3 line || [[ -n $line ]]; do
        line="${line//$'\r'/}"
        [[ -z ${line//[[:space:]]/} || $line =~ ^[[:space:]]*# ]] && continue
        user=""; full=""; email=""; groups=""
        IFS=',' read -r user full email groups <<< "$line"
        user=$(trim "$user"); full=$(trim "$full")
        email=$(trim "$email"); groups=$(trim "$groups")
        [[ ${user,,} == username ]] && continue          # ข้ามบรรทัดหัวตาราง
        "$fn" "$user" "$full" "$email" "$groups"
        case $? in
            0) OK=$((OK + 1)) ;;
            2) ;;                       # ข้ามโดยตั้งใจ ไม่นับในสรุป
            *) FAIL=$((FAIL + 1)) ;;
        esac
    done 3< "$file"
    info "สรุป: สำเร็จ $OK รายการ, ไม่สำเร็จ/ข้าม $FAIL รายการ"
}

#------------------------------ เพิ่ม/ลบผู้ใช้ (หลายคนจากไฟล์) ------------------
add_users_from_file() {
    local file="$1"
    info "เพิ่มผู้ใช้จากไฟล์: $file"
    for_each_record "$file" add_user
    [[ -f $CRED_FILE ]] && info "รายการรหัสผ่านอยู่ที่: $CRED_FILE"
}

_del_record() { del_user "$1"; }

del_users_from_file() {
    local file="$1"
    info "ลบผู้ใช้จากไฟล์: $file"
    if [[ $ASSUME_YES != yes ]]; then
        confirm "ยืนยันลบผู้ใช้ทุกคนในไฟล์ (รวม home directory)?" || { info "ยกเลิก"; return 1; }
        ASSUME_YES=yes          # ถามครั้งเดียวสำหรับทั้งไฟล์
        for_each_record "$file" _del_record
        ASSUME_YES=no
    else
        for_each_record "$file" _del_record
    fi
}

#------------------------------ ส่งเมลจากไฟล์ตั้งต้น ----------------------------
_ONLY_USER=""
_mail_record() {              # user full email groups
    local user="$1" full="$2" email="$3" pass
    [[ -n $_ONLY_USER && $user != "$_ONLY_USER" ]] && return 2
    if [[ -z $email ]]; then
        warn "'$user' ไม่มีอีเมลในไฟล์ตั้งต้น"
        return 1
    fi
    if ! pass=$(lookup_password "$user"); then
        warn "ไม่พบรหัสผ่านของ '$user' ใน $CRED_FILE"
        return 1
    fi
    send_credentials "$user" "$full" "$email" "$pass"
}

send_mail_from_file() {       # input_file [username]
    local file="$1"
    _ONLY_USER="${2:-}"
    for_each_record "$file" _mail_record
    _ONLY_USER=""
}

#------------------------------ เมนูโต้ตอบ -------------------------------------
menu() {
    local c u f e g file
    while :; do
        cat <<'EOF'

============ User Manager ============
 1) เพิ่มผู้ใช้ 1 คน
 2) เพิ่มผู้ใช้หลายคนจากไฟล์
 3) ลบผู้ใช้ 1 คน
 4) ลบผู้ใช้หลายคนจากไฟล์
 5) เพิ่มกลุ่ม
 6) ลบกลุ่ม
 7) ส่งอีเมล username/password จากไฟล์ตั้งต้น
 0) ออก
======================================
EOF
        read -rp "เลือก: " c
        case $c in
            1) read -rp "username: " u
               read -rp "ชื่อ-นามสกุล: " f
               read -rp "อีเมล (เว้นว่างได้): " e
               read -rp "กลุ่ม (คั่นด้วย ; เว้นว่างได้): " g
               if [[ -n $e ]]; then
                   confirm "ส่งอีเมลรหัสผ่านให้ทันทีหรือไม่?" && SEND_MAIL=yes
               fi
               add_user "$u" "$f" "$e" "$g"; SEND_MAIL=no ;;
            2) read -rp "path ไฟล์ผู้ใช้: " file
               confirm "ส่งอีเมลรหัสผ่านให้ทุกคนทันทีหรือไม่?" && SEND_MAIL=yes
               add_users_from_file "$file"; SEND_MAIL=no ;;
            3) read -rp "username ที่จะลบ: " u
               del_user "$u" ;;
            4) read -rp "path ไฟล์ผู้ใช้: " file
               del_users_from_file "$file" ;;
            5) read -rp "ชื่อกลุ่ม: " g
               add_group "$g" ;;
            6) read -rp "ชื่อกลุ่ม: " g
               del_group "$g" ;;
            7) read -rp "path ไฟล์ตั้งต้น: " file
               read -rp "เฉพาะ username (เว้นว่าง = ทุกคน): " u
               send_mail_from_file "$file" "$u" ;;
            0|q) break ;;
            *) warn "ตัวเลือกไม่ถูกต้อง" ;;
        esac
    done
}

usage() {
    cat <<EOF
วิธีใช้: sudo $0 [ตัวเลือก] <คำสั่ง> [อาร์กิวเมนต์]

คำสั่ง
  add-user   <username> "<Full Name>" [email] [group1;group2]   เพิ่มผู้ใช้ 1 คน
  add-users  <file>                                             เพิ่มผู้ใช้หลายคนจากไฟล์
  del-user   <username> [--keep-home]                           ลบผู้ใช้ 1 คน
  del-users  <file>                                             ลบผู้ใช้หลายคนจากไฟล์
  add-group  <group> [gid]                                      เพิ่มกลุ่ม
  del-group  <group>                                            ลบกลุ่ม
  send-mail  <file> [username]                                  ส่ง username/password ทางอีเมล
  menu                                                          เมนูโต้ตอบ (ค่าเริ่มต้นถ้าไม่ใส่คำสั่ง)

ตัวเลือก
  -m, --mail   ส่งอีเมลรหัสผ่านทันทีหลังสร้างผู้ใช้ (ใช้กับ add-user / add-users)
  -y, --yes    ไม่ถามยืนยัน (ใช้กับคำสั่งลบ)
  -o <file>    ไฟล์เก็บรหัสผ่าน (ค่าเริ่มต้น: $CRED_FILE)

ตัวอย่าง
  sudo $0 add-users users.txt --mail
  sudo $0 add-user somchai "Somchai Jaidee" somchai@example.com staff;dev
  sudo $0 send-mail users.txt somchai
  sudo $0 -y del-users users.txt
EOF
}

#------------------------------ main -------------------------------------------
main() {
    local -a args=()
    while (($#)); do
        case $1 in
            -m|--mail) SEND_MAIL=yes ;;
            -y|--yes)  ASSUME_YES=yes ;;
            -o)        shift; CRED_FILE="${1:?ต้องระบุชื่อไฟล์หลัง -o}" ;;
            -h|--help|help) usage; exit 0 ;;
            *)         args+=("$1") ;;
        esac
        shift
    done

    local cmd="${args[0]:-menu}"
    require_root

    case $cmd in
        add-user)  [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   add_user "${args[1]}" "${args[2]:-}" "${args[3]:-}" "${args[4]:-}" ;;
        add-users) [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   add_users_from_file "${args[1]}" ;;
        del-user)  [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   if [[ ${args[2]:-} == --keep-home ]]; then
                       del_user "${args[1]}" yes
                   else
                       del_user "${args[1]}" no
                   fi ;;
        del-users) [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   del_users_from_file "${args[1]}" ;;
        add-group) [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   add_group "${args[1]}" "${args[2]:-}" ;;
        del-group) [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   del_group "${args[1]}" ;;
        send-mail) [[ ${#args[@]} -ge 2 ]] || { usage; exit 1; }
                   send_mail_from_file "${args[1]}" "${args[2]:-}" ;;
        menu)      menu ;;
        *)         err "ไม่รู้จักคำสั่ง '$cmd'"; usage; exit 1 ;;
    esac
}

main "$@"

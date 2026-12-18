#
# PXB-3963: --no-lock and --no-backup-locks disable the backup locks that
# --lock-ddl=ON and --lock-ddl=REDUCED rely on. Combining them with an explicit
# --lock-ddl other than OFF must make --backup fail instead of silently
# taking the backup with --lock-ddl=OFF.
#
# No server is needed: the check runs before xtrabackup connects to the
# server. Combinations that pass the check are pointed at a non-existent
# socket, so reaching the connection failure proves the check let them through.
#

. inc/common.sh

workdir=$TEST_VAR_ROOT/lock_ddl_no_lock_conflict
mkdir -p $workdir

conflict_msg="cannot be used with --no-lock or --no-backup-locks"
connect_msg="Failed to connect to MySQL server"

# run_backup <log_name> <xtrabackup options...>
# Runs --backup against a non-existent socket and expects it to fail.
function run_backup()
{
  local log=$workdir/$1.log
  shift
  run_cmd_expect_failure $XB_BIN "$@" --backup \
    --target-dir=$workdir/backup \
    --socket=$workdir/no_server.sock > $log 2>&1
}

# expect_conflict <log_name> <expected error message>
function expect_conflict()
{
  local log=$workdir/$1.log
  grep -q -- "$2" $log || die "expected error '$2' not found in $log"
  if grep -q "$connect_msg" $log ; then
    die "xtrabackup tried to connect despite conflicting options, see $log"
  fi
}

# expect_no_conflict <log_name>
function expect_no_conflict()
{
  local log=$workdir/$1.log
  if grep -q "$conflict_msg" $log ; then
    die "unexpected lock-ddl conflict error in $log"
  fi
  grep -q "$connect_msg" $log \
    || die "xtrabackup did not get to the connection step, see $log"
}

lock_ddl_values="none bare ON OFF REDUCED"
no_lock_values="none no-lock no-backup-locks both"

for lock_ddl in $lock_ddl_values ; do
  for no_lock in $no_lock_values ; do
    name="lock_ddl_${lock_ddl}_${no_lock}"
    args="--no-defaults"
    expected_value=""

    case $lock_ddl in
      none)    ;;
      bare)    args="$args --lock-ddl" ; expected_value="ON" ;;
      *)       args="$args --lock-ddl=$lock_ddl" ; expected_value="$lock_ddl" ;;
    esac

    case $no_lock in
      none)            ;;
      no-lock)         args="$args --no-lock" ;;
      no-backup-locks) args="$args --no-backup-locks" ;;
      both)            args="$args --no-lock --no-backup-locks" ;;
    esac

    vlog "Case: lock-ddl=$lock_ddl, $no_lock"
    run_backup $name $args

    if [ "$no_lock" != "none" ] && [ -n "$expected_value" ] && \
       [ "$expected_value" != "OFF" ] ; then
      expect_conflict $name "--lock-ddl=$expected_value $conflict_msg"
    else
      expect_no_conflict $name
    fi
  done
done

vlog "Case: conflicting options from a defaults file"
cat > $workdir/conflict.cnf <<EOF
[xtrabackup]
lock_ddl=REDUCED
no_lock
EOF
run_backup cnf_conflict --defaults-file=$workdir/conflict.cnf
expect_conflict cnf_conflict "--lock-ddl=REDUCED $conflict_msg"

vlog "Case: --no-lock from a defaults file, --lock-ddl=OFF on the command line"
cat > $workdir/no_lock.cnf <<EOF
[xtrabackup]
no_lock
EOF
run_backup cnf_no_conflict --defaults-file=$workdir/no_lock.cnf --lock-ddl=OFF
expect_no_conflict cnf_no_conflict

# --prepare reads the lock-ddl type from the backup metadata, so the same
# options must not be rejected there. It fails later on the missing backup.
vlog "Case: conflicting options are not rejected by --prepare"
run_cmd_expect_failure $XB_BIN --no-defaults --prepare --lock-ddl=REDUCED \
  --no-lock --target-dir=$workdir/no_such_backup > $workdir/prepare.log 2>&1
if grep -q "$conflict_msg" $workdir/prepare.log ; then
  die "--prepare rejected --lock-ddl with --no-lock, see $workdir/prepare.log"
fi
grep -q "cannot my_setwd" $workdir/prepare.log \
  || die "--prepare did not get to reading the backup, see $workdir/prepare.log"

rm -rf $workdir

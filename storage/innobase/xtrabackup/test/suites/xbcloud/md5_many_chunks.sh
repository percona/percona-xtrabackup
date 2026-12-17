################################################################################
# PXB-3989: xbcloud put --md5 slows down as the number of chunks grows.
#
# Uploads the same 20000 one-byte files without --md5 and with it, and
# compares the CPU time of xbcloud.  With the bug every chunk copies the whole
# md5 list, so the --md5 upload uses several times the CPU of the plain one.
# Without it both use the same.  The test also checks the uploaded .md5 file:
# one line per chunk, and the md5 of a few chunks.
#
# Needs the MinIO client (mc) to read the .md5 file and single chunks: set
# XBCLOUD_MC or put mc in PATH.
################################################################################
. inc/xbcloud_common.sh
is_xbcloud_credentials_set
is_minio_server || skip_test "requires MinIO to read bucket contents"

MC_BIN=${XBCLOUD_MC:-$(command -v mc 2>/dev/null || true)}
[ -n "$MC_BIN" ] && [ -x "$MC_BIN" ] \
    || skip_test "requires the MinIO client: set XBCLOUD_MC or put mc in PATH"

ENDPOINT=$(echo "$XBCLOUD_CREDENTIALS" \
    | awk -F's3-endpoint=' '{print $2}' | awk '{print $1}' | tr -d "'")
ROOT_KEY=$(echo "$XBCLOUD_CREDENTIALS" \
    | awk -F's3-access-key=' '{print $2}' | awk '{print $1}' | tr -d "'")
ROOT_SECRET=$(echo "$XBCLOUD_CREDENTIALS" \
    | awk -F's3-secret-key=' '{print $2}' | awk '{print $1}' | tr -d "'")
[ -n "$ENDPOINT" ] && [ -n "$ROOT_KEY" ] && [ -n "$ROOT_SECRET" ] \
    || skip_test "XBCLOUD_CREDENTIALS lacks s3-endpoint/access-key/secret-key"

start_server

# mc keeps its configuration under $HOME, which is not writable in the test
# image.  Credentials go in MC_HOST_<alias>, not on the command line.
MC="$MC_BIN --config-dir $topdir/mcconf"
export MC_HOST_pxb="${ENDPOINT%%://*}://${ROOT_KEY}:${ROOT_SECRET}@${ENDPOINT#*://}"

BUCKET="pxbmd5chunks-${uuid}"
XB_FLAGS="--storage=s3 --s3-endpoint=${ENDPOINT} --s3-bucket=${BUCKET} \
--s3-access-key=${ROOT_KEY} --s3-secret-key=${ROOT_SECRET} --s3-bucket-lookup=path"

$MC mb -p "pxb/${BUCKET}" >/dev/null 2>&1 || die "could not create bucket ${BUCKET}"

# The bucket is all the test leaves outside $topdir, which run.sh removes.
cleanup_md5_many_chunks() {
    local rc=$?
    $MC rb --force "pxb/${BUCKET}" >/dev/null 2>&1 || true
    return $rc
}
trap cleanup_md5_many_chunks EXIT

FILES=20000
CHUNKS=$((2 * FILES + 2))

vlog "create a stream of $FILES one-byte files"
mkdir $topdir/src
cd $topdir/src
for ((i = 0; i < FILES; i += 1000)); do
    d=$(printf 'dir_%04d' $((i / 1000)))
    mkdir $d
    for ((j = i; j < i + 1000; j++)); do
        printf x > $d/$(printf 'fake_file_%07d.txt' $j)
    done
    xbstream -c $d/*.txt >> $topdir/many.xbstream
done
printf x > xtrabackup_tablespaces
xbstream -c xtrabackup_tablespaces >> $topdir/many.xbstream
cd - >/dev/null

# Runs xbcloud put <options> and sets cpu_ms to its user + system CPU time.
put_cpu_ms() {
    local t
    local TIMEFORMAT='%U %S'
    local LC_ALL=C
    t=$( { time xbcloud put --parallel=64 $XB_FLAGS "$@" \
               < $topdir/many.xbstream > $topdir/put.log 2>&1; } 2>&1 ) \
        || die "xbcloud put $* failed: $(tail -3 $topdir/put.log)"
    # time prints last; with run.sh -g the shell trace comes before it
    cpu_ms=$(echo "$t" | awk 'END {printf "%d", ($1 + $2) * 1000}')
}

put_cpu_ms --skip-md5 plain
plain_ms=$cpu_ms
put_cpu_ms --md5 md5
md5_ms=$cpu_ms
vlog "xbcloud put CPU: plain ${plain_ms} ms, --md5 ${md5_ms} ms"

# The test passes when the --md5 upload used at most 3 times the CPU of the
# plain one.  Both uploads send the same chunks from the same machine, so the
# only extra work --md5 has is building the md5 list.  Without the bug that is
# almost free: 2.9 against 2.8 seconds.  With it the list is copied on every
# chunk: 18 against 2.8 seconds, 6 times more.  3 lies between the two.  Wall
# time is not compared: at this size it is the same with and without the bug.
[ $md5_ms -le $((3 * plain_ms)) ] \
    || die "PXB-3989: put --md5 used ${md5_ms} ms of CPU, plain put ${plain_ms} ms"

# The md5 file has one "<md5>  <chunk name>" line for every uploaded chunk.
$MC cat "pxb/${BUCKET}/md5.md5" > $topdir/md5.list
lines=$(wc -l < $topdir/md5.list)
[ $lines -eq $CHUNKS ] \
    || die "md5 file has $lines lines, expected $CHUNKS"

# Download 5 random chunks and compare their md5 with the line in the file.
shuf -n 5 $topdir/md5.list > $topdir/md5.sample || die "shuf failed"
while read -r sum name; do
    actual=$($MC cat "pxb/${BUCKET}/md5/${name}" | md5sum | cut -d' ' -f1)
    [ "$actual" = "$sum" ] || die "md5 of chunk $name is $actual, md5 file has $sum"
done < $topdir/md5.sample

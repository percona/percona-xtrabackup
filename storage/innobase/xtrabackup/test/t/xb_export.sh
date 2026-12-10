. inc/common.sh
table_count=9
NUMBER_OF_CFG_FILES=11
if is_server_version_higher_than 8.0.28
then
  NUMBER_OF_CFG_FILES=15
  table_count=13
fi

vlog "total table to test $table_count "
function init_schema() {
    local database_name=$1
    local table_name=$2
    local columns_count=$3
    local part=$4

    local cmd="create database if not exists $database_name; "
    cmd+="create table $database_name.$table_name ("
    for ((c=1; c<=$columns_count; ++c ))
    do
        cmd+="c$c int,"
    done
    for ((c=1; c<=$columns_count; ++c ))
    do
        cmd+="index \`c$c\` (\`c$c\`),"
    done
    cmd=${cmd%?}
    cmd+=")"
    cmd+=" engine=InnoDB"
    if [ "$part" == "y" ] ; then
        cmd+=" PARTITION BY RANGE (c1)"
        cmd+=" (PARTITION p0 VALUES LESS THAN (10) ENGINE = InnoDB,"
        cmd+=" PARTITION p1 VALUES LESS THAN (50) ENGINE = InnoDB,"
        cmd+=" PARTITION p2 VALUES LESS THAN MAXVALUE ENGINE = InnoDB)"
    fi

    echo $cmd

    echo "$cmd" | run_cmd $MYSQL $MYSQL_ARGS
}

function insert_data() {
    local database_name=$1
    local table_name=$2
    local columns_count=$3
    local rows_count=$4

    local cmd="INSERT INTO $database_name.$table_name VALUES"
    local val=0
    for ((r=1; r<=$rows_count; ++r ))
    do
        cmd+="("
        for ((c=1; c<=$columns_count; ++c ))
        do
            cmd+="$val,"
            ((++val))
        done
        cmd=${cmd%?}
        cmd+="),"
    done
    cmd=${cmd%?}
    cmd+=";"
    echo "$cmd" | run_cmd $MYSQL $MYSQL_ARGS
}

function create_tables() {
  ### check if we can import all column types in mysql
  mysql -e 'create table test4(
    col1 bool,
    col2 int,
    col3 float,
    col4 double,
    col5 timestamp,
    col6 long,
    col7 date,
    col8 time,
    col9 datetime,
    col10 year,
    col11 varchar(20),
    col12 bit,
    col13 decimal,
    col14 blob,
    col16 json,
    col17 mediumtext,
    col18 enum("01","2"),
    col19 SET("0","1","2"),
    col20 varchar(255) character set latin1
    )' incremental_sample;

  mysql -e 'CREATE TABLE test5(a int, b int, PRIMARY KEY (a), KEY (b DESC))' incremental_sample
  mysql -e 'CREATE TABLE test6(a int)' incremental_sample
  mysql -e 'ALTER TABLE test6 ADD COLUMN v1 VARCHAR(255), ALGORITHM=INSTANT' incremental_sample
  mysql -e 'CREATE TABLE test7(a int) row_format=compressed' incremental_sample
  mysql -e 'CREATE TABLE test8(c1 INT) ENGINE = InnoDB' incremental_sample
  mysql -e 'ALTER TABLE test8 ADD COLUMN c2 INT DEFAULT 500' incremental_sample

  ### If we can insert without duplicate key error after import
  mysql -e 'CREATE TABLE test9(c1 SERIAL) ENGINE = InnoDB' incremental_sample

  if is_server_version_higher_than 8.0.28
  then
    mysql -e 'CREATE TABLE test10(c1 INT, c3  INT DEFAULT 500)  ENGINE = InnoDB' incremental_sample
    mysql -e 'INSERT INTO test10 VALUES (1,1);' incremental_sample
    mysql -e 'ALTER TABLE test10 ADD COLUMN c2 INT DEFAULT 500 AFTER c1, ALGORITHM=INSTANT' incremental_sample
    mysql -e 'CREATE TABLE test11(c1 INT, c3  INT DEFAULT 500)  ENGINE = InnoDB' incremental_sample
    mysql -e 'INSERT INTO test11 VALUES (1,1);' incremental_sample
    mysql -e 'ALTER TABLE test11 ADD COLUMN c2 INT DEFAULT 500 AFTER c1, ADD COLUMN c4 INT,  ALGORITHM=INSTANT' incremental_sample
    mysql -e 'INSERT INTO test11 VALUES (1,1,1,1);' incremental_sample
    mysql -e 'ALTER TABLE test11 DROP COLUMN c3, ALGORITHM=INSTANT' incremental_sample
  fi

  # To verify that import tablespace is successful for tables created using
  # CREATE TABLE LIKE queries
  mysql -e 'CREATE TABLE test12 LIKE test4' incremental_sample

  # To verify that import tablespace is successful for tables with a non
  # default charset
  mysql -e 'CREATE TABLE test13 LIKE test4' incremental_sample
  mysql -e 'ALTER TABLE test13 CONVERT TO CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci' incremental_sample
}


mysql_extra_args="--innodb_file_per_table "

# Starting database server
start_server $mysql_extra_args

backup_dir=$topdir/xb_export_backup
rm -rf $backup_dir
mkdir $backup_dir
indices_count=10
rows_count=3

# Pre-5.6.0 secnario: not too many indexes, both .exp files generated Ok.
max_indices_count=30
exp_files_count=2


if is_server_version_higher_than 5.6.0
then
    # Post-5.6.0 scenario: many indexes, only one .exp file is generated.
    # Despite that both .cfg are generated and both tables can be imported.
    max_indices_count=64
    exp_files_count=1
fi

# Loading table schema
init_schema incremental_sample test1 $max_indices_count "n"
init_schema incremental_sample test2 $indices_count "n"
init_schema incremental_sample test3 $indices_count "y"

# Adding some data to database
insert_data incremental_sample test1 $max_indices_count $rows_count
insert_data incremental_sample test2 $indices_count $rows_count

create_tables;
mysql -e 'INSERT INTO test9 VALUES(null)' incremental_sample

checksum_1=`checksum_table incremental_sample test1`
rowsnum_1=`${MYSQL} ${MYSQL_ARGS} -Ns -e "select count(*) from test1" incremental_sample`

vlog "rowsnum_1 is $rowsnum_1"
vlog "checksum_1 is $checksum_1"

# Performing table backup
xtrabackup --datadir=$mysql_datadir --backup --target-dir=$backup_dir
vlog "Table was backed up"

vlog "Re-initializing database server"
stop_server
rm -rf ${MYSQLD_DATADIR}
start_server $mysql_extra_args
init_schema incremental_sample test1 $max_indices_count "n"
init_schema incremental_sample test2 $indices_count "n"
init_schema incremental_sample test3 $indices_count "y"

create_tables


vlog "Database was re-initialized"
for ((c=1; c<=$table_count; ++c ))
do
  mysql -e "alter table test$c discard tablespace;" incremental_sample
done

xtrabackup --datadir=$mysql_datadir --prepare --export \
    --target-dir=$backup_dir

ls -tlr $backup_dir/incremental_sample/*cfg
cfg_count1=`find $backup_dir/incremental_sample -name '*.cfg' | wc -l`

# Get the timestamp of the .cfg file created in the first --export
timestamp_1=$(stat -c %Y "$backup_dir/incremental_sample/test1.cfg")

# Run --prepare --export once again to verify that .cfg files are overwritten when it is run for the second time
xtrabackup --datadir=$mysql_datadir --prepare --export \
    --target-dir=$backup_dir

ls -tlr $backup_dir/incremental_sample/*cfg
cfg_count2=`find $backup_dir/incremental_sample -name '*.cfg' | wc -l`

# Get the timestamp of the .cfg file created in the second --export
timestamp_2=$(stat -c %Y "$backup_dir/incremental_sample/test1.cfg")

# Compare the timestamps
if [ "$timestamp_2" -gt "$timestamp_1" ]; then
    vlog "The .cfg generated by PXB in the second attempt has a newer timestamp."
else
    vlog "The .cfg generated by PXB in the second attempt does not have a newer timestamp."
    exit -1
fi

if [ $cfg_count1 != $cfg_count2 ]; then
    vlog "Number of .cfg files created is different in the second attempt"
fi

cfg_count=$cfg_count1

vlog "Verifying .cfg files in backup, expecting ${NUMBER_OF_CFG_FILES}."
if [ $cfg_count -ne ${NUMBER_OF_CFG_FILES} ]
then
   vlog "Expecting ${NUMBER_OF_CFG_FILES} cfg files. Found only $cfg_count"
   exit -1
fi

run_cmd cp $backup_dir/incremental_sample/test* $mysql_datadir/incremental_sample/

for ((c=1; c<=$table_count; ++c ))
do
  mysql -e "alter table test$c import tablespace" incremental_sample
done

vlog "Table has been imported"

mysql -e "INSERT INTO test9 VALUES(null)" incremental_sample

vlog "Cheking checksums"
checksum_2=`checksum_table incremental_sample test1`
vlog "checksum_2 is $checksum_2"
rowsnum_1=`${MYSQL} ${MYSQL_ARGS} -Ns -e "select count(*) from test1" incremental_sample`
vlog "rowsnum_1 is $rowsnum_1"

if [ "$checksum_1" != "$checksum_2"  ]
then
    vlog "Checksums are not equal"
    exit -1
fi

vlog "Checksums are OK"

# Tablespace import is asynchronous, so shutdown the server to have
# consistent backup results. Otherwise we risk ending up with no test.ibd
# in the backup in case importing has not finished before taking backup

shutdown_server
start_server $mysql_extra_args

# Some testing queries
mysql -e "select count(*) from test1;" incremental_sample
mysql -e "show create table test9;" incremental_sample

# Performing full backup of imported table
mkdir -p $topdir/backup/full

xtrabackup --datadir=$mysql_datadir --backup --target-dir=$topdir/backup/full

xtrabackup --datadir=$mysql_datadir --prepare --apply-log-only \
    --target-dir=$topdir/backup/full

xtrabackup --datadir=$mysql_datadir --prepare \
    --target-dir=$topdir/backup/full

mysql -e "delete from test1;" incremental_sample

stop_server

rm -rf $mysql_datadir
xtrabackup --datadir=$mysql_datadir --copy-back \
	--target-dir=$topdir/backup/full

start_server $mysql_extra_args

vlog "Cheking checksums"
checksum_3=`checksum_table incremental_sample test1`
vlog "checksum_3 is $checksum_3"

if [ "$checksum_3" != "$checksum_2"  ]
then
    vlog "Checksums are not equal"
    exit -1
fi

vlog "Checksums are OK"

stop_server

rm -rf $backup_dir
rm -rf $mysql_datadir
rm -rf $topdir/backup/

vlog "#PXB-2797: Schema mismatch when importing table with full-text index from backup"

start_server

mysql test <<EOF
CREATE TABLE test.t1 (
  c1 int NOT NULL AUTO_INCREMENT,
  c2 varchar(50) NOT NULL,
  PRIMARY KEY (c1),
  FULLTEXT KEY idx (c2)
) ENGINE=InnoDB;
INSERT INTO test.t1 (c2) values ("text1");
INSERT INTO test.t1 (c2) values ("text2");

CREATE TABLE test.t2 (
  c1 int NOT NULL AUTO_INCREMENT,
  c2 int NOT NULL,
  c3 int NOT NULL,
  PRIMARY KEY (c1),
  INDEX idx1 (c2 ASC),
  UNIQUE INDEX idx2 (c2 DESC),
  INDEX idx3 (c2 ASC, c3 DESC)
) ENGINE=InnoDB;
INSERT INTO test.t2 (c2, c3) values (1000, 2000);
INSERT INTO test.t2 (c2, c3) values (2000, 3000);
INSERT INTO test.t2 (c2, c3) values (3000, 4000);

CREATE TABLE test.t3 (
  c1 int NOT NULL AUTO_INCREMENT,
  c2 GEOMETRY NOT NULL,
  PRIMARY KEY (c1),
  SPATIAL INDEX idx (c2)
) ENGINE=InnoDB;
INSERT INTO test.t3 (c2) values (ST_GeomFromText('POINT(1 1)'));
INSERT INTO test.t3 (c2) values (ST_GeomFromText('LINESTRING(15 5,15 25)'));
INSERT INTO test.t3 (c2) values (ST_GeomFromText('POLYGON((65 0,75 25,85 0,75 5,65 0))'));
EOF

xtrabackup --backup --target-dir=$topdir/backup 

record_db_state test

shutdown_server

xtrabackup --prepare --export --target-dir=$topdir/backup

start_server

mysql -e "ALTER TABLE test.t1 DISCARD TABLESPACE;"
cp $topdir/backup/test/t1.ibd $mysql_datadir/test/t1.ibd
cp $topdir/backup/test/t1.cfg $mysql_datadir/test/t1.cfg
mysql -e "ALTER TABLE test.t1 IMPORT TABLESPACE;"

mysql -e "ALTER TABLE test.t2 DISCARD TABLESPACE;"
cp $topdir/backup/test/t2.ibd $mysql_datadir/test/t2.ibd
cp $topdir/backup/test/t2.cfg $mysql_datadir/test/t2.cfg
mysql -e "ALTER TABLE test.t2 IMPORT TABLESPACE;"

mysql -e "ALTER TABLE test.t3 DISCARD TABLESPACE;"
cp $topdir/backup/test/t3.ibd $mysql_datadir/test/t3.ibd
cp $topdir/backup/test/t3.cfg $mysql_datadir/test/t3.cfg
mysql -e "ALTER TABLE test.t3 IMPORT TABLESPACE;"

verify_db_state test
rm -rf $topdir/backup/

vlog "Schema mismatch when importing tables with indexed virtual columns from backup"

mysql test <<EOF
CREATE TABLE test.t_vcol1 (
  id INT NOT NULL PRIMARY KEY,
  v TINYINT GENERATED ALWAYS AS (id % 2) VIRTUAL,
  INDEX idx_v (v)
) ENGINE=InnoDB;
INSERT INTO test.t_vcol1 (id) VALUES (1), (2), (3);

CREATE TABLE test.t_vcol2 (
  id INT NOT NULL PRIMARY KEY,
  s VARCHAR(50),
  vs VARCHAR(50) GENERATED ALWAYS AS (UPPER(s)) VIRTUAL,
  INDEX idx_vs_full (vs),
  INDEX idx_vs_prefix (vs(5))
) ENGINE=InnoDB;
INSERT INTO test.t_vcol2 (id, s) VALUES (1, 'hello world'), (2, 'foo bar');

CREATE TABLE test.t_vcol3 (
  id INT NOT NULL PRIMARY KEY,
  v1 TINYINT GENERATED ALWAYS AS (id % 2) VIRTUAL,
  v2 TINYINT GENERATED ALWAYS AS (id % 3) VIRTUAL,
  v3 TINYINT GENERATED ALWAYS AS (id % 4) VIRTUAL,
  v4 TINYINT GENERATED ALWAYS AS (id % 5) VIRTUAL,
  v5 SMALLINT GENERATED ALWAYS AS (id + 1) VIRTUAL,
  INDEX idx_v5 (v5)
) ENGINE=InnoDB;
INSERT INTO test.t_vcol3 (id) VALUES (10), (20);
EOF

xtrabackup --backup --target-dir=$topdir/backup

record_db_state test

shutdown_server

xtrabackup --prepare --export --target-dir=$topdir/backup

start_server

for tbl in t_vcol1 t_vcol2 t_vcol3; do
  mysql -e "ALTER TABLE test.$tbl DISCARD TABLESPACE;"
  cp $topdir/backup/test/$tbl.ibd $mysql_datadir/test/$tbl.ibd
  cp $topdir/backup/test/$tbl.cfg $mysql_datadir/test/$tbl.cfg
  mysql -e "ALTER TABLE test.$tbl IMPORT TABLESPACE;"
done

verify_db_state test
rm -rf $topdir/backup/

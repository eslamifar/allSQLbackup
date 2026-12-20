#!/usr/bin/env bash
# Synthetic and disposable only: both servers run in new containers with no published port.
set -euo pipefail
trap 'docker rm -f "${source_db:-}" "${restore_db:-}" >/dev/null 2>&1 || true; if [[ -n ${lab:-} ]]; then rm -rf -- "$lab"; fi' EXIT
lab=$(mktemp -d)
export PD_MYSQL_FIXTURE_DIR="$lab"
source_db="pd-source-${RANDOM}-$$"
restore_db="pd-restore-${RANDOM}-$$"
image=mysql:8.0.41
for db in "$source_db" "$restore_db"; do
  docker run -d --name "$db" -e MYSQL_ROOT_PASSWORD=fixture_admin_only -v "$lab:$lab" "$image" --event-scheduler=OFF >/dev/null
  ready=0
  for _ in {1..90}; do
    if docker exec -e MYSQL_PWD=fixture_admin_only "$db" mysql -h127.0.0.1 -uroot -e 'SELECT 1' >/dev/null 2>&1; then ready=1; break; fi
    sleep 2
  done
  [[ $ready == 1 ]] || { echo 'Disposable MySQL failed to start.' >&2; exit 1; }
done
docker exec -i -e MYSQL_PWD=fixture_admin_only "$source_db" mysql -h127.0.0.1 -uroot <<'SQL'
CREATE DATABASE pd_fixture;
USE pd_fixture;
-- Reproduce the reported legacy Joomla zero-date data without changing global SQL mode.
SET @old_fixture_sql_mode=@@SESSION.sql_mode;
SET SESSION sql_mode='';
CREATE TABLE legacy_dates (id INT NOT NULL PRIMARY KEY, published_on DATE NOT NULL DEFAULT '0000-00-00') ENGINE=InnoDB;
INSERT INTO legacy_dates (id) VALUES (1);
INSERT INTO legacy_dates VALUES (2,'2026-01-02');
SET SESSION sql_mode=@old_fixture_sql_mode;
CREATE TABLE tx (id INT NOT NULL PRIMARY KEY) ENGINE=InnoDB;
CREATE TABLE non_tx (id INT NOT NULL PRIMARY KEY) ENGINE=MyISAM;
CREATE TABLE mem (id INT NOT NULL PRIMARY KEY) ENGINE=MEMORY;
INSERT INTO tx VALUES (7);
INSERT INTO non_tx VALUES (11);
INSERT INTO mem VALUES (13);
CREATE SQL SECURITY INVOKER VIEW sample_view AS SELECT id FROM tx;
CREATE TRIGGER sample_trigger BEFORE INSERT ON tx FOR EACH ROW SET NEW.id = ABS(NEW.id);
CREATE FUNCTION sample_f() RETURNS INT DETERMINISTIC NO SQL RETURN 17;
CREATE PROCEDURE sample_p() SQL SECURITY DEFINER SELECT 23;
CREATE EVENT sample_event ON SCHEDULE EVERY 1 YEAR DO INSERT IGNORE INTO tx VALUES (19);
CREATE USER 'pd_app'@'127.0.0.1' IDENTIFIED BY 'fixture_app_only';
GRANT SELECT, INSERT, UPDATE, DELETE ON pd_fixture.* TO 'pd_app'@'127.0.0.1';
CREATE USER 'pd_no_body'@'127.0.0.1' IDENTIFIED BY 'fixture_no_body_only';
GRANT SELECT, SHOW VIEW, LOCK TABLES, TRIGGER, EVENT ON pd_fixture.* TO 'pd_no_body'@'127.0.0.1';
GRANT EXECUTE ON PROCEDURE pd_fixture.sample_p TO 'pd_no_body'@'127.0.0.1';
CREATE USER 'pd_backup'@'127.0.0.1' IDENTIFIED BY 'fixture_backup_only';
GRANT SELECT, SHOW VIEW, LOCK TABLES, TRIGGER, EVENT ON pd_fixture.* TO 'pd_backup'@'127.0.0.1';
GRANT SHOW_ROUTINE ON *.* TO 'pd_backup'@'127.0.0.1';
SQL
printf '#!/usr/bin/env bash\nexec docker exec %q mysql "$@"\n' "$source_db" > "$lab/mysql"
printf '#!/usr/bin/env bash\nexec docker exec %q mysqldump "$@"\n' "$source_db" > "$lab/mysqldump"
chmod +x "$lab/mysql" "$lab/mysqldump"
export PD_MYSQL_FIXTURE_MYSQL="$lab/mysql"
export PD_MYSQL_FIXTURE_DUMP="$lab/mysqldump"
unreadable=$(docker exec -e MYSQL_PWD=fixture_no_body_only "$source_db" mysql -h127.0.0.1 -upd_no_body --batch --skip-column-names -e "SELECT COUNT(*) - COUNT(ROUTINE_DEFINITION) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA='pd_fixture' AND ROUTINE_NAME='sample_p'")
[[ "$unreadable" == '1' ]] || { echo 'Fixture routine is not visible-but-unreadable.' >&2; exit 1; }
pwsh -NoLogo -NoProfile -File "$(dirname "$0")/Test-MySqlBackup.ps1" -Integration
# Keep zero-date validation enabled on the restore session. Only the dump may
# change its own session mode; the operator must not weaken server settings.
{
  printf "SET SESSION sql_mode='STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE';\n"
  cat "$lab/verified.sql"
  printf "\nSELECT @@SESSION.sql_mode;\n"
} | docker exec -i -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names > "$lab/restore-mode.txt"
grep -Fxq 'STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE' "$lab/restore-mode.txt"
legacy_dates=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e "SELECT CONCAT_WS(':',id,published_on) FROM legacy_dates ORDER BY id")
[[ "$legacy_dates" == 
got=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e 'SELECT (SELECT SUM(id) FROM tx),(SELECT SUM(id) FROM non_tx),(SELECT SUM(id) FROM mem),(SELECT SUM(id) FROM sample_view),sample_f(),(SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=DATABASE()),(SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA=DATABASE())')
[[ "$got" == $'7\t11\t13\t7\t17\t1\t1' ]] || { echo 'Disposable restore content differs.' >&2; exit 1; }
procedure=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e 'CALL sample_p()')
[[ "$procedure" == '23' ]] || { echo 'Restored procedure result differs.' >&2; exit 1; }
echo 'PASS: separate MySQL 8.0.41 restore contains all table rows, view, routine, trigger and event.'
1:0000-00-00\n2:2026-01-02' ]] || { echo 'Legacy date rows were not preserved.' >&2; exit 1; }
legacy_default=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e "SELECT COLUMN_DEFAULT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='legacy_dates' AND COLUMN_NAME='published_on'")
[[ "$legacy_default" == '0000-00-00' ]] || { echo 'Legacy zero-date default was not preserved.' >&2; exit 1; }
echo 'PASS: legacy zero-date rows/default survived restore and session SQL mode was restored.'
got=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e 'SELECT (SELECT SUM(id) FROM tx),(SELECT SUM(id) FROM non_tx),(SELECT SUM(id) FROM mem),(SELECT SUM(id) FROM sample_view),sample_f(),(SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=DATABASE()),(SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA=DATABASE())')
[[ "$got" == $'7\t11\t13\t7\t17\t1\t1' ]] || { echo 'Disposable restore content differs.' >&2; exit 1; }
procedure=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e 'CALL sample_p()')
[[ "$procedure" == '23' ]] || { echo 'Restored procedure result differs.' >&2; exit 1; }
echo 'PASS: separate MySQL 8.0.41 restore contains all table rows, view, routine, trigger and event.'

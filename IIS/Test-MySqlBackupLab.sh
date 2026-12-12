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
CREATE TABLE tx (id INT NOT NULL PRIMARY KEY) ENGINE=InnoDB;
CREATE TABLE non_tx (id INT NOT NULL PRIMARY KEY) ENGINE=MyISAM;
CREATE TABLE mem (id INT NOT NULL PRIMARY KEY) ENGINE=MEMORY;
INSERT INTO tx VALUES (7);
INSERT INTO non_tx VALUES (11);
INSERT INTO mem VALUES (13);
CREATE SQL SECURITY INVOKER VIEW sample_view AS SELECT id FROM tx;
CREATE TRIGGER sample_trigger BEFORE INSERT ON tx FOR EACH ROW SET NEW.id = ABS(NEW.id);
CREATE FUNCTION sample_f() RETURNS INT DETERMINISTIC NO SQL RETURN 17;
CREATE EVENT sample_event ON SCHEDULE EVERY 1 YEAR DO INSERT IGNORE INTO tx VALUES (19);
CREATE USER 'pd_app'@'localhost' IDENTIFIED BY 'fixture_app_only';
GRANT SELECT, INSERT, UPDATE, DELETE ON pd_fixture.* TO 'pd_app'@'localhost';
CREATE USER 'pd_backup'@'localhost' IDENTIFIED BY 'fixture_backup_only';
GRANT SELECT, SHOW VIEW, LOCK TABLES, TRIGGER, EVENT ON pd_fixture.* TO 'pd_backup'@'localhost';
GRANT SHOW_ROUTINE ON *.* TO 'pd_backup'@'localhost';
SQL
printf '#!/usr/bin/env bash\nexec docker exec %q mysql "$@"\n' "$source_db" > "$lab/mysql"
printf '#!/usr/bin/env bash\nexec docker exec %q mysqldump "$@"\n' "$source_db" > "$lab/mysqldump"
chmod +x "$lab/mysql" "$lab/mysqldump"
export PD_MYSQL_FIXTURE_MYSQL="$lab/mysql"
export PD_MYSQL_FIXTURE_DUMP="$lab/mysqldump"
pwsh -NoLogo -NoProfile -File "$(dirname "$0")/Test-MySqlBackup.ps1" -Integration
docker exec -i -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot < "$lab/verified.sql"
got=$(docker exec -e MYSQL_PWD=fixture_admin_only "$restore_db" mysql -h127.0.0.1 -uroot --batch --skip-column-names pd_fixture -e 'SELECT (SELECT SUM(id) FROM tx),(SELECT SUM(id) FROM non_tx),(SELECT SUM(id) FROM mem),(SELECT SUM(id) FROM sample_view),sample_f(),(SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=DATABASE()),(SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA=DATABASE())')
[[ "$got" == $'7\t11\t13\t7\t17\t1\t1' ]] || { echo 'Disposable restore content differs.' >&2; exit 1; }
echo 'PASS: separate MySQL 8.0.41 restore contains all table rows, view, routine, trigger and event.'

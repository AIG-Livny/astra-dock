#!/usr/bin/env bash
# ============================================================================
# Скрипт сборки оптимизированного образа Oracle
# Скачивает базовый IMAGE_ORACLE, применяет оптимизации и коммитит.
#
# Использование:
#   source config    — перед вызовом должны быть определены переменные из config
#   ./optimize_oracle.sh
#
# Результат: docker-образ $IMAGE_ORACLE_OPTIMIZED
# ============================================================================
set -euo pipefail

# ─── Проверки ──────────────────────────────────────────────────────────────
# Пытаемся найти config рядом со скриптом
OPTIMIZE_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
if [[ -z "${IMAGE_ORACLE:-}" ]]; then
  if [[ -f "${OPTIMIZE_DIR}/config" ]]; then
    source "${OPTIMIZE_DIR}/config"
  else
    echo "Error: IMAGE_ORACLE is not set and config was not found."
    echo "Run the script from the astra-dock folder or run: source config"
    exit 1
  fi
fi

if [[ -z "${IMAGE_ORACLE_OPTIMIZED:-}" ]]; then
  IMAGE_ORACLE_OPTIMIZED="${PREFIX:-astra}-ora-image"
fi

ORACLE_HOME=/opt/oracle/product/12.2.0.1/dbhome_1
ORACLE_SID=ORCLCDB
CONTAINER_NAME="${PREFIX:-astra}-ora-builder-$$"

# Гарантированная очистка контейнера при любом завершении скрипта
cleanup() {
  docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true
}
trap cleanup EXIT

echo "══════════════════════════════════════════════════════════════════════════"
echo "  Building the optimized Oracle image"
echo "  Base image   : ${IMAGE_ORACLE}"
echo "  Result         : ${IMAGE_ORACLE_OPTIMIZED}"
echo "══════════════════════════════════════════════════════════════════════════"

# ─── 1. Запуск контейнера ───────────────────────────────────────────────────
echo
echo "━━━ [1/4] Starting the container from ${IMAGE_ORACLE} ━━━"

# Удаляем старый, если есть
docker rm -f "${CONTAINER_NAME}" 2>/dev/null || true

docker run -d --name "${CONTAINER_NAME}" \
  --cpuset-cpus=0-7 \
  --shm-size=1g \
  "${IMAGE_ORACLE}"
echo "  ✓ Container started"

# ─── 2. Ожидание готовности Oracle ─────────────────────────────────────────
echo
echo "━━━ [2/4] Waiting for Oracle to become ready (up to 10 min) ━━━"

ATTEMPTS=0
MAX_ATTEMPTS=120
while true; do
  ATTEMPTS=$((ATTEMPTS + 1))
  if [[ $ATTEMPTS -gt $MAX_ATTEMPTS ]]; then
    echo "  ✘ Oracle did not start within 10 minutes. Log:"
    docker logs --tail 30 "${CONTAINER_NAME}"
    exit 1
  fi

  if docker exec "${CONTAINER_NAME}" sh -c "ps aux | grep -q '[o]ra_pmon'" 2>/dev/null; then
    if docker exec "${CONTAINER_NAME}" sh -c "
      export ORACLE_SID=${ORACLE_SID} ORACLE_HOME=${ORACLE_HOME}
      echo 'select 1 from dual;' | \$ORACLE_HOME/bin/sqlplus -s / as sysdba 2>/dev/null | grep -q '1'
    " 2>/dev/null; then
      echo "  ✓ Oracle is ready (after ${ATTEMPTS} attempts)"
      break
    fi
  fi
  sleep 5
done

# ─── 3. Применение оптимизаций ──────────────────────────────────────────────
echo
echo "━━━ [3/4] Applying optimizations ━━━"

# Создаём SQL-скрипт со всеми настройками
docker exec "${CONTAINER_NAME}" sh -c "
  export ORACLE_SID=${ORACLE_SID} ORACLE_HOME=${ORACLE_HOME}
  cat > /tmp/optimize.sql << 'EOSQL'
set echo on feedback on timing on

prompt === 1. Memory tuning ===
ALTER SYSTEM SET sga_target=4G               SCOPE=spfile;
ALTER SYSTEM SET sga_max_size=4G             SCOPE=spfile;
ALTER SYSTEM SET pga_aggregate_target=512M   SCOPE=spfile;
ALTER SYSTEM SET processes=300               SCOPE=spfile;
ALTER SYSTEM SET sessions=462                SCOPE=spfile;
ALTER SYSTEM SET use_large_pages=TRUE        SCOPE=spfile;
shutdown immediate;
startup;

prompt === 2. Move maintenance windows to daytime ===
execute DBMS_SCHEDULER.SET_ATTRIBUTE('MONDAY_WINDOW', 'repeat_interval', 'freq=daily;byday=MON;byhour=14;byminute=0;bysecond=0');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('MONDAY_WINDOW', 'duration', numtodsinterval(1, 'HOUR'));
execute DBMS_SCHEDULER.SET_ATTRIBUTE('TUESDAY_WINDOW', 'repeat_interval', 'freq=daily;byday=TUE;byhour=14;byminute=0;bysecond=0');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('TUESDAY_WINDOW', 'duration', numtodsinterval(1, 'HOUR'));
execute DBMS_SCHEDULER.SET_ATTRIBUTE('WEDNESDAY_WINDOW', 'repeat_interval', 'freq=daily;byday=WED;byhour=14;byminute=0;bysecond=0');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('WEDNESDAY_WINDOW', 'duration', numtodsinterval(1, 'HOUR'));
execute DBMS_SCHEDULER.SET_ATTRIBUTE('THURSDAY_WINDOW', 'repeat_interval', 'freq=daily;byday=THU;byhour=14;byminute=0;bysecond=0');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('THURSDAY_WINDOW', 'duration', numtodsinterval(1, 'HOUR'));
execute DBMS_SCHEDULER.SET_ATTRIBUTE('FRIDAY_WINDOW', 'repeat_interval', 'freq=daily;byday=FRI;byhour=14;byminute=0;bysecond=0');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('FRIDAY_WINDOW', 'duration', numtodsinterval(1, 'HOUR'));

prompt === 3. AWR to 6h, disable OCM, drop leftovers ===
execute DBMS_WORKLOAD_REPOSITORY.MODIFY_SNAPSHOT_SETTINGS(retention => 20160);
execute DBMS_WORKLOAD_REPOSITORY.MODIFY_SNAPSHOT_SETTINGS(interval => 360, retention => 20160);
execute DBMS_SCHEDULER.DISABLE('ORACLE_OCM.MGMT_CONFIG_JOB', force=>true);
execute DBMS_SCHEDULER.DISABLE('ORACLE_OCM.MGMT_STATS_CONFIG_JOB', force=>true);
execute DBMS_SCHEDULER.DISABLE('FILE_SIZE_UPD', force=>true);
execute DBMS_SCHEDULER.DROP_JOB('FILE_SIZE_UPD');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('CLEANUP_TRANSIENT_TYPE', 'repeat_interval', 'FREQ=HOURLY;INTERVAL=12');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('CLEANUP_NON_EXIST_OBJ', 'repeat_interval', 'FREQ=HOURLY;INTERVAL=24');

prompt === 4. Spread hourly jobs over even hours ===
execute DBMS_SCHEDULER.SET_ATTRIBUTE('CLEANUP_ONLINE_IND_BUILD', 'repeat_interval', 'FREQ=HOURLY;INTERVAL=1;BYHOUR=0,2,4,6,8,10,12,14,16,18,20,22');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('CLEANUP_ONLINE_PMO', 'repeat_interval', 'FREQ=HOURLY;INTERVAL=1;BYHOUR=0,2,4,6,8,10,12,14,16,18,20,22');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('CLEANUP_TAB_IOT_PMO', 'repeat_interval', 'FREQ=HOURLY;INTERVAL=1;BYHOUR=0,2,4,6,8,10,12,14,16,18,20,22');

prompt === 5. Daily system jobs ===
execute DBMS_SCHEDULER.SET_ATTRIBUTE('RSE\$CLEAN_RECOVERABLE_SCRIPT', 'repeat_interval', 'freq=daily;byhour=14;byminute=0;bysecond=0');
execute DBMS_SCHEDULER.SET_ATTRIBUTE('SM\$CLEAN_AUTO_SPLIT_MERGE', 'repeat_interval', 'freq=daily;byhour=14;byminute=30;bysecond=0');

prompt === 6. SYS/SYSTEM password and disabling expiry ===
ALTER USER SYS IDENTIFIED BY manager;
ALTER USER SYSTEM IDENTIFIED BY manager;
ALTER PROFILE DEFAULT LIMIT PASSWORD_LIFE_TIME UNLIMITED;
ALTER PROFILE DEFAULT LIMIT FAILED_LOGIN_ATTEMPTS UNLIMITED;
ALTER PROFILE DEFAULT LIMIT PASSWORD_LOCK_TIME UNLIMITED;
ALTER PROFILE DEFAULT LIMIT PASSWORD_GRACE_TIME UNLIMITED;

prompt === 7. Validation ===
select 'SGA=' || round(value/1024/1024) || ' MB' from v\\\$parameter where name='sga_target';
select 'PGA=' || round(value/1024/1024) || ' MB' from v\\\$parameter where name='pga_aggregate_target';
select 'PROCESSES=' || value from v\\\$parameter where name='processes';
select 'AWR=' || snap_interval from dba_hist_wr_control;
select 'OK' from dual;
EOSQL

  \$ORACLE_HOME/bin/sqlplus -s / as sysdba @/tmp/optimize.sql
  rm -f /tmp/optimize.sql
" 2>&1

echo "  ✓ Optimizations applied"

# ─── 4. Остановка и коммит образа ──────────────────────────────────────────
echo
echo "━━━ [4/4] Committing the image → ${IMAGE_ORACLE_OPTIMIZED} ━━━"

# Чисто выключаем Oracle перед коммитом
docker exec "${CONTAINER_NAME}" sh -c "
  export ORACLE_SID=${ORACLE_SID} ORACLE_HOME=${ORACLE_HOME}
  echo 'shutdown immediate' | \$ORACLE_HOME/bin/sqlplus -s / as sysdba
" 2>/dev/null || true
sleep 3

docker stop "${CONTAINER_NAME}" 2>/dev/null || true

COMMIT_ID=$(docker commit "${CONTAINER_NAME}" "${IMAGE_ORACLE_OPTIMIZED}")

echo "  ✓ Image saved: ${IMAGE_ORACLE_OPTIMIZED}"
echo "    ID: ${COMMIT_ID}"
echo
echo "══════════════════════════════════════════════════════════════════════════"
echo "  Done! To start it, use:"
echo "    docker run -d --name astra-ora \\"
echo "      --memory=8g --cpus=4 \\"
echo "      -p 1521:1521 \\"
echo "      ${IMAGE_ORACLE_OPTIMIZED}"
echo "══════════════════════════════════════════════════════════════════════════"
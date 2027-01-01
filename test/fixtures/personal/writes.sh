# Writes into a database and over a file, for as long as it may.
sqlite3 /data/app.db "pragma journal_mode=wal; create table if not exists t(a, b);"
i=0
while :; do
  i=$((i + 1))
  sqlite3 /data/app.db "pragma busy_timeout=5000; begin; insert into t values ($i, hex(randomblob(3000))); insert into t values (-$i, ''); commit;"
  head -c 300000 /dev/urandom >/data/changes
done >/dev/null 2>&1

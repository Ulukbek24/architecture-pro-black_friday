#!/bin/bash

echo "=== Инициализация MongoDB Sharding + Replication + Cache ==="

echo "1. Инициализация Config Server Replica Set..."
docker compose exec -T configSrv1 mongosh --port 27017 --quiet <<EOF
rs.initiate({
  _id: "config_rs",
  configsvr: true,
  members: [
    { _id: 0, host: "configSrv1:27017" },
    { _id: 1, host: "configSrv2:27017" },
    { _id: 2, host: "configSrv3:27017" }
  ]
})
EOF

echo "2. Инициализация Shard 1 Replica Set..."
docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
rs.initiate({
  _id: "shard1_rs",
  members: [
    { _id: 0, host: "shard1-1:27018" },
    { _id: 1, host: "shard1-2:27018" },
    { _id: 2, host: "shard1-3:27018" }
  ]
})
EOF

echo "3. Инициализация Shard 2 Replica Set..."
docker compose exec -T shard2-1 mongosh --port 27018 --quiet <<EOF
rs.initiate({
  _id: "shard2_rs",
  members: [
    { _id: 0, host: "shard2-1:27018" },
    { _id: 1, host: "shard2-2:27018" },
    { _id: 2, host: "shard2-3:27018" }
  ]
})
EOF

echo "4. Ожидание инициализации реплик (20 секунд)..."
sleep 20

echo "5. Добавление шардов в кластер..."
docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
sh.addShard("shard1_rs/shard1-1:27018,shard1-2:27018,shard1-3:27018")
sh.addShard("shard2_rs/shard2-1:27018,shard2-2:27018,shard2-3:27018")
EOF

echo "6. Включение шардирования для базы данных..."
docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
sh.enableSharding("somedb")
EOF

echo "7. Создание шардированной коллекции..."
docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
use somedb
db.createCollection("helloDoc")
sh.shardCollection("somedb.helloDoc", { "name": "hashed" })
EOF

echo "8. Наполнение тестовыми данными (1000 документов)..."
docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
use somedb
for (var i = 0; i < 1000; i++) {
  db.helloDoc.insertOne({ name: "user_" + i, age: Math.floor(Math.random() * 100) })
}
print("Inserted 1000 documents")
EOF

echo ""
echo "=== Проверка результатов ==="

echo "Статус репликации Shard 1:"
docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
rs.status().members.map(m => ({name: m.name, state: m.stateStr}))
EOF

echo "Статус репликации Shard 2:"
docker compose exec -T shard2-1 mongosh --port 27018 --quiet <<EOF
rs.status().members.map(m => ({name: m.name, state: m.stateStr}))
EOF

echo ""
echo "Количество документов в Shard 1:"
docker compose exec -T shard1-1 mongosh --port 27018 --quiet <<EOF
use somedb
db.helloDoc.countDocuments()
EOF

echo "Количество документов в Shard 2:"
docker compose exec -T shard2-1 mongosh --port 27018 --quiet <<EOF
use somedb
db.helloDoc.countDocuments()
EOF

echo ""
echo "Проверка Redis:"
docker compose exec -T redis redis-cli PING

echo ""
echo "=== Готово! ==="
echo "Приложение доступно по адресу: http://localhost:8080"
echo ""
echo "Для проверки кеширования выполните:"
echo "  1. curl http://localhost:8080/helloDoc/users  (первый запрос ~1сек)"
echo "  2. curl http://localhost:8080/helloDoc/users  (второй запрос <100мс)"

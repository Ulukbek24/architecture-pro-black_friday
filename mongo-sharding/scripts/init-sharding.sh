#!/bin/bash

echo "=== Инициализация MongoDB Sharding ==="

echo "1. Инициализация Config Server..."
docker compose exec -T configSrv mongosh --port 27017 --quiet <<EOF
rs.initiate({
  _id: "config_rs",
  configsvr: true,
  members: [
    { _id: 0, host: "configSrv:27017" }
  ]
})
EOF

echo "2. Инициализация Shard 1..."
docker compose exec -T shard1 mongosh --port 27018 --quiet <<EOF
rs.initiate({
  _id: "shard1_rs",
  members: [
    { _id: 0, host: "shard1:27018" }
  ]
})
EOF

echo "3. Инициализация Shard 2..."
docker compose exec -T shard2 mongosh --port 27019 --quiet <<EOF
rs.initiate({
  _id: "shard2_rs",
  members: [
    { _id: 0, host: "shard2:27019" }
  ]
})
EOF

echo "4. Ожидание инициализации реплик (15 секунд)..."
sleep 15

echo "5. Добавление шардов в кластер..."
docker compose exec -T mongos_router mongosh --port 27020 --quiet <<EOF
sh.addShard("shard1_rs/shard1:27018")
sh.addShard("shard2_rs/shard2:27019")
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

echo "Количество документов в Shard 1:"
docker compose exec -T shard1 mongosh --port 27018 --quiet <<EOF
use somedb
db.helloDoc.countDocuments()
EOF

echo "Количество документов в Shard 2:"
docker compose exec -T shard2 mongosh --port 27019 --quiet <<EOF
use somedb
db.helloDoc.countDocuments()
EOF

echo ""
echo "=== Готово! ==="
echo "Приложение доступно по адресу: http://localhost:8080"

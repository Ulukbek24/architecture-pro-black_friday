# Архитектурный документ: MongoDB и Cassandra для интернет-магазина «Мобильный мир»

## Оглавление

1. [Задание 7: Проектирование схем коллекций для шардирования](#задание-7-проектирование-схем-коллекций-для-шардирования)
2. [Задание 8: Выявление и устранение «горячих» шардов](#задание-8-выявление-и-устранение-горячих-шардов)
3. [Задание 9: Настройка чтения с реплик и консистентность](#задание-9-настройка-чтения-с-реплик-и-консистентность)
4. [Задание 10: Миграция на Cassandra](#задание-10-миграция-на-cassandra)

---

## Задание 7: Проектирование схем коллекций для шардирования

### 7.1 Коллекция `orders` (Заказы)

#### Схема документа

```javascript
{
  _id: ObjectId,
  order_id: String,           // Уникальный идентификатор заказа
  user_id: String,            // Идентификатор клиента
  created_at: ISODate,        // Дата и время оформления
  items: [                    // Список товаров
    {
      product_id: String,
      name: String,
      quantity: Number,
      price: Number
    }
  ],
  status: String,             // "pending", "paid", "shipped", "delivered", "cancelled"
  total_amount: Number,       // Общая сумма заказа
  geo_zone: String            // Геозона: "moscow", "spb", "ekb", etc.
}
```

#### Выбор shard-ключа

**Shard-ключ:** `{ user_id: "hashed" }`

**Обоснование:**
- **Равномерное распределение:** Hashed sharding обеспечивает равномерное распределение данных по шардам, избегая "горячих" шардов
- **Основные операции:** Поиск истории заказов по `user_id` — самая частая операция. При hashed sharding все заказы пользователя находятся на одном шарде, что обеспечивает эффективные запросы
- **Запись:** Новые заказы равномерно распределяются между шардами благодаря хешированию

**Альтернатива (отклонена):** `{ geo_zone: 1, created_at: 1 }` — может создать "горячие" шарды при неравномерном распределении заказов по регионам

#### Команды MongoDB

```javascript
// Включение шардирования
sh.enableSharding("shop")

// Создание индекса
db.orders.createIndex({ user_id: "hashed" })

// Шардирование коллекции
sh.shardCollection("shop.orders", { user_id: "hashed" })

// Дополнительные индексы для запросов
db.orders.createIndex({ user_id: 1, created_at: -1 })  // История заказов
db.orders.createIndex({ order_id: 1 }, { unique: true })  // Поиск по ID заказа
db.orders.createIndex({ status: 1 })  // Фильтр по статусу
```

---

### 7.2 Коллекция `products` (Товары)

#### Схема документа

```javascript
{
  _id: ObjectId,
  product_id: String,         // Уникальный идентификатор товара
  name: String,               // Наименование
  category: String,           // Категория: "electronics", "audio", "accessories"
  price: Number,              // Цена
  stock: {                    // Остатки по геозонам
    "moscow": Number,
    "spb": Number,
    "ekb": Number,
    "nsk": Number
  },
  attributes: {               // Дополнительные атрибуты
    color: String,
    size: String,
    brand: String
  },
  updated_at: ISODate
}
```

#### Выбор shard-ключа

**Shard-ключ:** `{ product_id: "hashed" }`

**Обоснование:**
- **Равномерное распределение:** Hashed sharding по `product_id` обеспечивает равномерное распределение товаров по всем шардам, исключая "горячие" шарды
- **Высокая кардинальность:** `product_id` уникален для каждого товара, что гарантирует хорошее распределение хеш-значений
- **Частые обновления остатков:** Операции обновления `stock` равномерно распределяются между шардами

**Важно:** Запросы по категориям (`{ category: "electronics" }`) будут выполняться как scatter-gather (на всех шардах), но это покрывается **индексом на уровне каждого шарда**:

```javascript
db.products.createIndex({ category: 1, price: 1 })
```

Такой индекс обеспечивает эффективную фильтрацию и сортировку по категории и цене на каждом шарде, после чего mongos объединяет результаты.

**Альтернатива (отклонена):** `{ category: 1, product_id: 1 }` (ranged compound key) — создаст "горячие" шарды для популярных категорий (например, "Электроника" с 70% запросов).

#### Команды MongoDB

```javascript
// Создание индекса для shard key
db.products.createIndex({ product_id: "hashed" })

// Шардирование коллекции
sh.shardCollection("shop.products", { product_id: "hashed" })

// Индексы для покрытия запросов по категориям (на каждом шарде)
db.products.createIndex({ category: 1, price: 1 })  // Фильтр по категории и цене
db.products.createIndex({ category: 1, name: 1 })   // Сортировка по имени в категории
db.products.createIndex({ product_id: 1 }, { unique: true })  // Уникальность
db.products.createIndex({ name: "text" })  // Полнотекстовый поиск
```

---

### 7.3 Коллекция `carts` (Корзины)

#### Схема документа

```javascript
{
  _id: ObjectId,
  user_id: String,            // null для гостей
  session_id: String,         // ID сессии для гостей
  items: [
    {
      product_id: String,
      quantity: Number
    }
  ],
  status: String,             // "active", "ordered", "abandoned"
  created_at: ISODate,
  updated_at: ISODate,
  expires_at: ISODate         // TTL для автоматической очистки
}
```

#### Выбор shard-ключа

**Shard-ключ:** `{ _id: "hashed" }`

**Обоснование:**
- **Равномерное распределение:** Корзины создаются часто и случайно, hashed _id обеспечивает равномерность
- **Паттерн доступа:** Корзина всегда запрашивается по конкретному идентификатору (user_id или session_id через дополнительные индексы)
- **Короткий жизненный цикл:** Корзины временные, TTL индекс автоматически удаляет старые записи
- **Высокая частота записи:** Добавление/удаление товаров — частые операции, распределение снижает нагрузку

#### Команды MongoDB

```javascript
// Шардирование по hashed _id
sh.shardCollection("shop.carts", { _id: "hashed" })

// Индексы для поиска активных корзин
db.carts.createIndex({ user_id: 1, status: 1 })
db.carts.createIndex({ session_id: 1, status: 1 })

// TTL индекс для автоматического удаления
db.carts.createIndex({ expires_at: 1 }, { expireAfterSeconds: 0 })
```

---

### 7.4 Сводная таблица shard-ключей

| Коллекция | Shard-ключ | Стратегия | Обоснование |
|-----------|------------|-----------|-------------|
| orders | `{ user_id: "hashed" }` | Hashed | Равномерное распределение, быстрый поиск по пользователю |
| products | `{ product_id: "hashed" }` | Hashed | Равномерное распределение, запросы по категориям покрываются индексами |
| carts | `{ _id: "hashed" }` | Hashed | Высокая частота записи, короткий жизненный цикл |

---

## Задание 8: Выявление и устранение «горячих» шардов

### 8.1 Метрики мониторинга

#### Ключевые метрики для отслеживания состояния шардов

| Метрика | Описание | Пороговое значение | Команда MongoDB |
|---------|----------|-------------------|-----------------|
| **opcounters** | Количество операций (insert, query, update, delete) | Дисбаланс >30% между шардами | `db.serverStatus().opcounters` |
| **connections** | Активные соединения | >80% от maxConns | `db.serverStatus().connections` |
| **repl lag** | Задержка репликации | >10 секунд | `rs.printSecondaryReplicationInfo()` |
| **lock %** | Процент времени блокировок | >5% | `db.serverStatus().locks` |
| **storage size** | Размер данных на шарде | Дисбаланс >20% | `db.stats()` |
| **chunk count** | Количество чанков на шарде | Дисбаланс >10% | `sh.status()` |
| **network I/O** | Сетевой трафик | Аномальные всплески | `db.serverStatus().network` |
| **CPU/Memory** | Использование ресурсов | >80% | Системный мониторинг |
| **currentOp** | Текущие операции | Долгие запросы >1s | `db.currentOp()` |

#### Команды для мониторинга (через mongos)

```javascript
// Проверка распределения чанков по шардам
db.getSiblingDB("config").chunks.aggregate([
  { $group: { _id: "$shard", count: { $sum: 1 } } },
  { $sort: { count: -1 } }
])

// Список всех шардов и их состояние
db.adminCommand({ listShards: 1 })

// Полный статус шардирования
sh.status()

// Детальная статистика коллекции по шардам
db.products.getShardDistribution()

// Проверка "горячих" коллекций
db.adminCommand({ top: 1 })

// Выявление медленных запросов (критично для диагностики!)
db.currentOp({ "secs_running": { $gte: 1 } })

// Анализ медленных запросов из профайлера
db.setProfilingLevel(1, { slowms: 100 })
db.system.profile.find().sort({ ts: -1 }).limit(10)
```

### 8.2 Выявление «горячих» шардов

#### Признаки "горячего" шарда

1. **Высокий CPU/Memory** на одном шарде при низком на других
2. **Большое количество операций** (opcounters) по сравнению с другими шардами
3. **Неравномерное распределение чанков**
4. **Высокий replication lag** на репликах этого шарда
5. **Частые таймауты** запросов к конкретному шарду
6. **Долгие операции** в `db.currentOp()`

#### Скрипт мониторинга (через mongos)

```javascript
// Скрипт для выявления дисбаланса нагрузки через mongos
function checkShardBalance() {
  print("=== Распределение чанков по шардам ===");
  db.getSiblingDB("config").chunks.aggregate([
    { $group: { _id: "$shard", chunks: { $sum: 1 } } },
    { $sort: { chunks: -1 } }
  ]).forEach(printjson);

  print("\n=== Размер данных по шардам ===");
  var shards = db.adminCommand({ listShards: 1 }).shards;
  shards.forEach(function(shard) {
    print(shard._id + ": " + shard.host);
  });

  print("\n=== Статус балансировщика ===");
  print("Balancer enabled: " + sh.getBalancerState());
  print("Balancer running: " + sh.isBalancerRunning());

  print("\n=== Долгие операции (>1 сек) ===");
  db.currentOp({ "secs_running": { $gte: 1 } }).inprog.forEach(function(op) {
    print("OpId: " + op.opid + ", Type: " + op.op +
          ", Secs: " + op.secs_running + ", NS: " + op.ns);
  });
}

checkShardBalance();

// Проверка распределения данных по категориям
db.products.aggregate([
  { $group: { _id: "$category", count: { $sum: 1 } } },
  { $sort: { count: -1 } }
])
```

### 8.3 Механизмы устранения дисбаланса

#### 8.3.1 Автоматическая балансировка

```javascript
// Включение балансировщика
sh.startBalancer()

// Настройка окна балансировки (ночное время)
db.getSiblingDB("config").settings.updateOne(
  { _id: "balancer" },
  { $set: { activeWindow: { start: "02:00", stop: "06:00" } } },
  { upsert: true }
)

// Проверка статуса балансировщика
sh.getBalancerState()
sh.isBalancerRunning()
```

#### 8.3.2 Ручное перемещение чанков

```javascript
// Перемещение конкретного чанка на другой шард
sh.moveChunk(
  "shop.products",
  { product_id: "prod_001" },
  "shard2"
)

// Разделение большого чанка
sh.splitAt(
  "shop.products",
  { product_id: "prod_500" }
)
```

#### 8.3.3 Zone Sharding для распределения нагрузки

```javascript
// Добавление тегов к шардам
sh.addShardToZone("shard1", "zone_a")
sh.addShardToZone("shard2", "zone_b")
sh.addShardToZone("shard3", "zone_c")

// Для hashed shard key можно распределить диапазоны хешей
// Это полезно при предварительном разбиении (pre-splitting)
```

#### 8.3.4 Изменение shard-ключа (resharding)

```javascript
// MongoDB 5.0+ поддерживает resharding
db.adminCommand({
  reshardCollection: "shop.products",
  key: { product_id: "hashed" }
})
```

### 8.4 Превентивные меры

| Мера | Описание | Реализация |
|------|----------|------------|
| **Мониторинг в реальном времени** | Dashboards с метриками | Prometheus + Grafana |
| **Алертинг** | Уведомления при дисбалансе | Alert при дисбалансе >20% |
| **Профилирование запросов** | Выявление медленных запросов | `db.setProfilingLevel(1)` + `currentOp` |
| **Регулярный аудит** | Еженедельная проверка распределения | Cron job со скриптом |
| **Capacity planning** | Планирование добавления шардов | При заполнении >70% |
| **Предварительное шардирование** | Pre-split чанков перед нагрузкой | `sh.splitAt()` заранее |

---

## Задание 9: Настройка чтения с реплик и консистентность

### 9.1 Таблица операций чтения

#### Коллекция `orders`

| Операция | Read Preference | Обоснование |
|----------|----------------|-------------|
| Создание заказа + списание остатков | **primary** | Требуется строгая консистентность, нельзя создать заказ на несуществующий товар |
| Получение статуса заказа (для пользователя) | **secondaryPreferred** | Допустима небольшая задержка, снижает нагрузку на primary |
| История заказов пользователя | **secondaryPreferred** | Исторические данные, консистентность не критична |
| Отображение статуса заказа (для оператора) | **primary** | Оператору нужны актуальные данные для принятия решений |
| Аналитика и отчёты | **secondary** | Только чтение, задержка допустима |

#### Коллекция `products`

| Операция | Read Preference | Обоснование |
|----------|----------------|-------------|
| Проверка остатков при оформлении заказа | **primary** | Критично! Риск продажи недоступного товара |
| Отображение карточки товара | **secondaryPreferred** | Допустима задержка до 1-2 сек, цена и описание меняются редко |
| Поиск и фильтрация товаров (каталог) | **secondaryPreferred** | Снижение нагрузки на primary |
| Обновление остатков | **primary** | Запись всегда на primary |
| Административная панель (редактирование) | **primary** | Нужны актуальные данные перед редактированием |

#### Коллекция `carts`

| Операция | Read Preference | Обоснование |
|----------|----------------|-------------|
| Получение текущей корзины | **primary** | Пользователь ожидает видеть актуальное состояние |
| Добавление товара в корзину | **primary** | Запись + чтение для подтверждения |
| Слияние гостевой и пользовательской корзины | **primary** | Критичная операция, требует консистентности |
| Очистка abandoned корзин (TTL) | **secondary** | Фоновая задача, задержка допустима |

### 9.2 Допустимая задержка репликации

| Коллекция | Макс. задержка | Обоснование |
|-----------|---------------|-------------|
| **orders** | 2 секунды | Для статуса заказа пользователю, критичные операции на primary |
| **products** | 1-2 секунды | Стандартная задержка репликации MongoDB, остатки критичны (primary) |
| **carts** | <1 секунды | Корзина должна быть актуальной, в основном читается с primary |

### 9.3 Настройка Read Preference в приложении

```python
from pymongo import MongoClient, ReadPreference

# Подключение с настройками
client = MongoClient(
    "mongodb://mongos_router:27020",
    readPreference="secondaryPreferred",
    maxStalenessSeconds=5  # Максимальная задержка реплики
)

db = client["shop"]

# Операции с разными Read Preference
# Критичные операции - primary
def check_stock(product_id):
    return db.products.with_options(
        read_preference=ReadPreference.PRIMARY
    ).find_one({"product_id": product_id})

# Каталог - secondary preferred
def get_catalog(category):
    return db.products.with_options(
        read_preference=ReadPreference.SECONDARY_PREFERRED
    ).find({"category": category})

# Аналитика - только secondary
def get_analytics():
    return db.orders.with_options(
        read_preference=ReadPreference.SECONDARY
    ).aggregate([...])
```

### 9.4 Настройка Write Concern

```javascript
// Для критичных операций (заказы)
db.orders.insertOne(
  { ... },
  { writeConcern: { w: "majority", j: true } }
)

// Для корзин - компромисс между скоростью и надёжностью
db.carts.updateOne(
  { ... },
  { $push: { items: { ... } } },
  { writeConcern: { w: 1, j: true } }
)
```

**Примечание по корзинам:** Используется `w: 1` с `j: true` (журналирование на primary). Это компромисс:
- **Плюс:** Быстрее чем `w: "majority"` — важно для UX при частых операциях с корзиной
- **Риск:** При падении primary до репликации данные могут потеряться
- **Митигация:** Потеря корзины некритична — пользователь может добавить товары заново. Для оформления заказа данные уже скопированы в `orders` с `w: "majority"`

### 9.5 Сводная таблица Read Preference

| Тип операции | Read Preference | Write Concern | Макс. задержка |
|--------------|-----------------|---------------|----------------|
| Создание заказа | primary | majority, j:true | — |
| Просмотр заказа (user) | secondaryPreferred | — | ≤2s |
| Проверка остатков | primary | — | — |
| Каталог товаров | secondaryPreferred | — | ≤2s |
| Работа с корзиной | primary | w:1, j:true | — |
| Аналитика | secondary | — | любая |

---

## Задание 10: Миграция на Cassandra

### 10.1 Анализ данных для миграции

#### Критерии выбора данных для Cassandra

| Критерий | MongoDB | Cassandra |
|----------|---------|-----------|
| Сложные транзакции | Да | Нет |
| Высокая скорость записи | Средняя | Высокая |
| Горизонтальное масштабирование | Ручное resharding | Автоматическое |
| Геораспределённость | Сложно | Встроенная |
| Гибкие запросы | Да | Ограниченные |
| Консистентность | Strong | Tunable |

#### Рекомендации по миграции

| Сущность | Мигрировать в Cassandra? | Обоснование |
|----------|-------------------------|-------------|
| **orders** | Частично (история) | Активные заказы в MongoDB (транзакции), история в Cassandra (масштабируемость) |
| **products** | Нет | Сложные запросы (фильтры, поиск), частые обновления остатков |
| **carts** | Да | Высокая частота записи, простые запросы по ключу, TTL |
| **user_sessions** | Да | Высокая нагрузка записи, простой доступ по session_id |
| **order_history** | Да | Append-only, партиционирование по user_id, временные запросы |

### 10.2 Модель данных Cassandra

#### 10.2.1 Таблица `carts`

```cql
CREATE KEYSPACE shop WITH replication = {
  'class': 'NetworkTopologyStrategy',
  'dc1': 3,
  'dc2': 3
};

USE shop;

CREATE TABLE carts (
  cart_id UUID,
  user_id TEXT,
  session_id TEXT,
  status TEXT,                    -- 'active', 'ordered', 'abandoned'
  created_at TIMESTAMP,
  updated_at TIMESTAMP,
  PRIMARY KEY ((cart_id))
) WITH default_time_to_live = 604800;  -- 7 дней TTL

CREATE TABLE cart_items (
  cart_id UUID,
  product_id TEXT,
  quantity INT,
  added_at TIMESTAMP,
  PRIMARY KEY ((cart_id), product_id)
);

-- Поиск активной корзины по user_id
CREATE TABLE carts_by_user (
  user_id TEXT,
  status TEXT,
  cart_id UUID,
  created_at TIMESTAMP,
  PRIMARY KEY ((user_id, status), created_at)
) WITH CLUSTERING ORDER BY (created_at DESC);

-- Поиск активной корзины по session_id
CREATE TABLE carts_by_session (
  session_id TEXT,
  status TEXT,
  cart_id UUID,
  created_at TIMESTAMP,
  PRIMARY KEY ((session_id, status), created_at)
) WITH CLUSTERING ORDER BY (created_at DESC);
```

**Partition Key:** `cart_id` — равномерное распределение корзин
**Clustering Key:** `product_id` в cart_items — сортировка товаров внутри корзины

**Обоснование:**
- Каждая корзина — отдельная партиция, нет "горячих" партиций
- Добавление товаров — upsert в `cart_items`
- Дополнительные таблицы для поиска по user_id/session_id

#### 10.2.2 Таблица `order_history`

```cql
CREATE TABLE order_history (
  user_id TEXT,
  order_year INT,                -- Часть составного partition key
  order_date DATE,
  order_id UUID,
  status TEXT,
  total_amount DECIMAL,
  items_count INT,
  geo_zone TEXT,
  PRIMARY KEY ((user_id, order_year), order_date, order_id)
) WITH CLUSTERING ORDER BY (order_date DESC, order_id DESC);

-- Детали заказа
CREATE TABLE order_details (
  order_id UUID,
  item_index INT,
  product_id TEXT,
  product_name TEXT,
  quantity INT,
  price DECIMAL,
  PRIMARY KEY ((order_id), item_index)
);
```

**Partition Key:** `(user_id, order_year)` — составной ключ для ограничения размера партиции
**Clustering Key:** `order_date DESC, order_id DESC` — последние заказы первыми

**Обоснование:**
- Добавление `order_year` в partition key предотвращает неограниченный рост партиции
- Даже активный пользователь с сотнями заказов в год не создаст слишком большую партицию
- Запрос истории за год — эффективная операция на одной партиции
- Запрос за несколько лет — параллельные запросы к нескольким партициям

#### 10.2.3 Таблица `user_sessions`

```cql
CREATE TABLE user_sessions (
  session_id TEXT,
  user_id TEXT,
  created_at TIMESTAMP,
  last_activity TIMESTAMP,
  device_info TEXT,
  ip_address TEXT,
  PRIMARY KEY ((session_id))
) WITH default_time_to_live = 86400;  -- 24 часа TTL

-- Активные сессии пользователя
CREATE TABLE sessions_by_user (
  user_id TEXT,
  session_id TEXT,
  last_activity TIMESTAMP,
  PRIMARY KEY ((user_id), last_activity, session_id)
) WITH CLUSTERING ORDER BY (last_activity DESC);
```

### 10.3 Стратегии восстановления целостности данных

#### 10.3.1 Сравнение стратегий

| Стратегия | Описание | Latency Impact | Использование |
|-----------|----------|----------------|---------------|
| **Hinted Handoff** | Временное хранение записей для недоступных нод | Низкий | Всегда включён |
| **Read Repair** | Исправление при чтении | Средний | При QUORUM чтении |
| **Anti-Entropy Repair** | Полная синхронизация через nodetool | Высокий (фоновый) | По расписанию |

#### 10.3.2 Рекомендации по сущностям

| Сущность | Hinted Handoff | Read Repair | Anti-Entropy | Обоснование |
|----------|----------------|-------------|--------------|-------------|
| **carts** | Да | При LOCAL_QUORUM | Еженедельно | Важна скорость, допустимы редкие несоответствия |
| **order_history** | Да | При QUORUM | Ежедневно | Критичная целостность истории |
| **user_sessions** | Да | Нет (ONE) | Нет | Короткий TTL, несоответствия не критичны |

#### 10.3.3 Настройка Consistency Level

```cql
-- Корзины: скорость важнее консистентности
-- Запись
INSERT INTO carts (...) VALUES (...);  -- с CL=LOCAL_QUORUM в драйвере
-- Чтение
SELECT * FROM carts WHERE cart_id = ?;  -- с CL=LOCAL_ONE в драйвере

-- История заказов: консистентность важнее
-- Запись и чтение с CL=QUORUM в драйвере

-- Сессии: максимальная скорость
-- CL=ONE для записи и чтения
```

**Пример настройки в приложении (Python):**

```python
from cassandra.cluster import Cluster
from cassandra.policies import DCAwareRoundRobinPolicy
from cassandra import ConsistencyLevel

cluster = Cluster(
    ['cassandra1', 'cassandra2', 'cassandra3'],
    load_balancing_policy=DCAwareRoundRobinPolicy(local_dc='dc1')
)
session = cluster.connect('shop')

# Для корзин - LOCAL_QUORUM запись, LOCAL_ONE чтение
cart_insert = session.prepare("INSERT INTO carts (...) VALUES (...)")
cart_insert.consistency_level = ConsistencyLevel.LOCAL_QUORUM

cart_select = session.prepare("SELECT * FROM carts WHERE cart_id = ?")
cart_select.consistency_level = ConsistencyLevel.LOCAL_ONE

# Для order_history - QUORUM
order_insert = session.prepare("INSERT INTO order_history (...) VALUES (...)")
order_insert.consistency_level = ConsistencyLevel.QUORUM
```

#### 10.3.4 Расписание Anti-Entropy Repair (nodetool)

```bash
# Ежедневный repair для order_history (критичные данные)
0 3 * * * nodetool repair -pr shop order_history order_details

# Еженедельный repair для carts
0 4 * * 0 nodetool repair -pr shop carts cart_items carts_by_user carts_by_session

# Полный incremental repair кластера раз в неделю
0 2 * * 0 nodetool repair -pr shop
```

**Примечание:** Начиная с Cassandra 4.0, параметр `read_repair_chance` на уровне таблицы deprecated. Read Repair выполняется автоматически при чтении с consistency level >= QUORUM. Для управления целостностью используйте:
- Выбор правильного Consistency Level
- Регулярный `nodetool repair`

### 10.4 Сводная архитектура после миграции

```
┌─────────────────────────────────────────────────────────────┐
│                        Приложение                           │
└─────────────┬───────────────────────────────┬───────────────┘
              │                               │
              ▼                               ▼
┌─────────────────────────┐     ┌─────────────────────────────┐
│        MongoDB          │     │         Cassandra           │
│  (Sharded + Replicated) │     │    (Multi-DC Cluster)       │
├─────────────────────────┤     ├─────────────────────────────┤
│ • products (catalog)    │     │ • carts                     │
│ • orders (active)       │     │ • order_history             │
│ • inventory             │     │ • user_sessions             │
│                         │     │                             │
│ Сложные запросы         │     │ Высокая скорость записи     │
│ Транзакции              │     │ Горизонтальное масштаб.     │
│ Гибкая схема            │     │ Геораспределённость         │
└─────────────────────────┘     └─────────────────────────────┘
```

### 10.5 План миграции

1. **Развернуть Cassandra кластер** (минимум 3 ноды в каждом DC)
2. **Создать схему таблиц** (keyspace, tables)
3. **Настроить двойную запись** (MongoDB + Cassandra)
   - Реализовать через Change Data Capture или в application layer
   - **Обработка конфликтов:** При ошибке записи в Cassandra — логировать в Dead Letter Queue и retry с экспоненциальной задержкой. При успехе в MongoDB, но ошибке в Cassandra — данные останутся консистентны в MongoDB (source of truth на этапе миграции)
4. **Мигрировать исторические данные** (bulk load через SSTableLoader)
5. **Переключить чтение** на Cassandra (canary deployment, 1% → 10% → 100%)
6. **Отключить запись** в MongoDB для мигрированных сущностей
7. **Мониторинг и оптимизация** (latency p99, repair status, compaction)

---

## Заключение

### Ключевые решения

1. **Шардирование MongoDB:**
   - orders: `{ user_id: "hashed" }`
   - products: `{ product_id: "hashed" }` (запросы по категориям покрываются индексами)
   - carts: `{ _id: "hashed" }`

2. **Мониторинг "горячих" шардов:**
   - Метрики: opcounters, chunk distribution, repl lag, currentOp
   - Команды через mongos: `sh.status()`, `db.adminCommand({ listShards: 1 })`
   - Автоматическая балансировка в ночное время

3. **Read Preference:**
   - Критичные операции (остатки, создание заказов) → primary
   - Каталог, история → secondaryPreferred (задержка ≤2s)
   - Аналитика → secondary

4. **Миграция на Cassandra:**
   - carts, order_history, user_sessions → Cassandra
   - products, active orders → остаются в MongoDB
   - Составной partition key `(user_id, order_year)` для order_history
   - Tunable consistency + nodetool repair вместо deprecated read_repair_chance

-- Runs on every start (spring.sql.init.mode=always). Trivial on purpose:
-- the lab is about the metrics, not the data model.
CREATE TABLE IF NOT EXISTS orders (
  id     SERIAL PRIMARY KEY,
  region VARCHAR(32)    NOT NULL,
  amount NUMERIC(12, 2) NOT NULL
);

INSERT INTO orders (region, amount)
SELECT 'eu-west', 42.00
WHERE NOT EXISTS (SELECT 1 FROM orders);

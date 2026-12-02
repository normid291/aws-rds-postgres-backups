-- Runs on the admin instance through SSM. Safe to run more than once.
-- The row count and the oldest timestamp are the evidence that rows written
-- before a failover are still there afterwards.
CREATE TABLE IF NOT EXISTS demo_items (
  id serial PRIMARY KEY,
  note text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO demo_items (note) VALUES ('written through SSM');

SELECT count(*) AS rows,
       min(created_at) AS oldest,
       max(created_at) AS newest
FROM demo_items;

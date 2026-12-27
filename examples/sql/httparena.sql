-- Minimal local data for /async-db and /fortunes in an empty database.
BEGIN;
CREATE TABLE items (
    id integer PRIMARY KEY,
    name text NOT NULL,
    category text NOT NULL,
    price integer NOT NULL,
    quantity integer NOT NULL,
    active boolean NOT NULL,
    tags jsonb NOT NULL,
    rating_score integer NOT NULL,
    rating_count integer NOT NULL
);
INSERT INTO items VALUES
    (1, 'Notebook', 'stationery', 15, 8, true, '["paper", "blue"]', 5, 2);

CREATE TABLE fortune (
    id integer PRIMARY KEY,
    message text NOT NULL
);
INSERT INTO fortune VALUES (1, 'Test & verify.');
COMMIT;

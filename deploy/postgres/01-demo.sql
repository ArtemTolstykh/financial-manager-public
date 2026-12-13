CREATE SCHEMA bootstrap_demo;

CREATE TABLE bootstrap_demo.operations (
    id integer PRIMARY KEY,
    booked_on date NOT NULL,
    description text NOT NULL,
    amount_kopecks bigint NOT NULL
);

INSERT INTO bootstrap_demo.operations (id, booked_on, description, amount_kopecks) VALUES
    (1, DATE '2026-01-05', 'Демонстрационное пополнение', 125000),
    (2, DATE '2026-01-06', 'Демонстрационная покупка', -24900);

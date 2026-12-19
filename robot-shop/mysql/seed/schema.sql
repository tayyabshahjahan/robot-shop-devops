-- Idempotent schema for RDS. Safe to apply on every run of the seed job.
-- (The cities tables come from the dump, loaded only when empty — see seed.sh.)

CREATE DATABASE IF NOT EXISTS cities DEFAULT CHARACTER SET latin1;

CREATE DATABASE IF NOT EXISTS ratings DEFAULT CHARACTER SET utf8mb4;

CREATE TABLE IF NOT EXISTS ratings.ratings (
    sku varchar(80) NOT NULL,
    avg_rating DECIMAL(3, 2) NOT NULL,
    rating_count INT NOT NULL,
    PRIMARY KEY (sku)
) ENGINE=InnoDB;

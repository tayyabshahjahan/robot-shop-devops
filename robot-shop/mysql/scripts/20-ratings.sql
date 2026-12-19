CREATE DATABASE ratings
DEFAULT CHARACTER SET 'utf8';

USE ratings;

CREATE TABLE ratings (
    sku varchar(80) NOT NULL,
    avg_rating DECIMAL(3, 2) NOT NULL,
    rating_count INT NOT NULL,
    PRIMARY KEY (sku)
) ENGINE=InnoDB;


-- LOCAL COMPOSE ONLY. On RDS the service connects as ratings_svc via IAM
-- authentication instead (see robot-shop-infra/infra/README.md).
--
-- MySQL 8 removed GRANT ... IDENTIFIED BY, so the user is created separately.
-- mysql_native_password because PHP's mysqlnd cannot complete
-- caching_sha2_password's full handshake over a non-TLS local connection.
CREATE USER IF NOT EXISTS 'ratings'@'%' IDENTIFIED WITH mysql_native_password BY 'iloveit';
GRANT SELECT, INSERT, UPDATE ON ratings.* TO 'ratings'@'%';


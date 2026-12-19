package com.instana.robotshop.shipping;

import java.sql.Connection;
import java.sql.SQLException;
import javax.sql.DataSource;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.datasource.AbstractDataSource;

/**
 * Retries getting a connection with exponential backoff, so the service rides
 * out a database that is still starting (docker compose) or briefly
 * unreachable (RDS maintenance, a network blip) instead of failing at once.
 *
 * A plain loop rather than an annotation-driven retry: this object is created
 * by a BeanPostProcessor, not by the container, so proxy-based annotations on
 * it are easy to get silently wrong. ~1+2.3+5.3+12+28+30+30... seconds: about
 * two minutes over 10 attempts before the error is surfaced.
 */
class RetryableDataSource extends AbstractDataSource {
    private static final Logger logger = LoggerFactory.getLogger(RetryableDataSource.class);

    static final int MAX_ATTEMPTS = 10;
    private static final long INITIAL_DELAY_MS = 1000;
    private static final double MULTIPLIER = 2.3;
    private static final long MAX_DELAY_MS = 30000;

    private final DataSource delegate;

    RetryableDataSource(DataSource delegate) {
        this.delegate = delegate;
    }

    @FunctionalInterface
    interface ConnectionSupplier {
        Connection get() throws SQLException;
    }

    @Override
    public Connection getConnection() throws SQLException {
        return withRetry(delegate::getConnection);
    }

    @Override
    public Connection getConnection(String username, String password) throws SQLException {
        return withRetry(() -> delegate.getConnection(username, password));
    }

    Connection withRetry(ConnectionSupplier supplier) throws SQLException {
        long delay = INITIAL_DELAY_MS;
        for (int attempt = 1; ; attempt++) {
            try {
                return supplier.get();
            } catch (SQLException e) {
                if (attempt >= MAX_ATTEMPTS) {
                    throw e;
                }
                logger.warn("database connection failed (attempt {}/{}): {}; retrying in {} ms",
                        attempt, MAX_ATTEMPTS, e.getMessage(), delay);
                sleep(delay);
                delay = Math.min((long) (delay * MULTIPLIER), MAX_DELAY_MS);
            }
        }
    }

    void sleep(long millis) throws SQLException {
        try {
            Thread.sleep(millis);
        } catch (InterruptedException ie) {
            Thread.currentThread().interrupt();
            throw new SQLException("interrupted while waiting to retry", ie);
        }
    }
}

package com.instana.robotshop.shipping;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;

import java.lang.reflect.Proxy;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.concurrent.atomic.AtomicInteger;

import org.junit.jupiter.api.Test;

class RetryableDataSourceTest {

    /** A data source whose sleeps are instant, so the test runs in milliseconds. */
    private static RetryableDataSource noDelay() {
        return new RetryableDataSource(null) {
            @Override
            void sleep(long millis) { }
        };
    }

    @Test
    void retriesUntilTheDatabaseAnswers() throws SQLException {
        AtomicInteger calls = new AtomicInteger();
        // Any Connection will do; only its identity is checked.
        Connection conn = (Connection) Proxy.newProxyInstance(
                Connection.class.getClassLoader(), new Class<?>[] {Connection.class}, (proxy, method, args) -> null);

        Connection got = noDelay().withRetry(() -> {
            if (calls.incrementAndGet() < 3) {
                throw new SQLException("connection refused");
            }
            return conn;
        });

        assertSame(conn, got);
        assertEquals(3, calls.get());
    }

    @Test
    void givesUpAfterMaxAttempts() {
        AtomicInteger calls = new AtomicInteger();
        SQLException e = assertThrows(SQLException.class, () -> noDelay().withRetry(() -> {
            calls.incrementAndGet();
            throw new SQLException("still down");
        }));
        assertEquals("still down", e.getMessage());
        assertEquals(RetryableDataSource.MAX_ATTEMPTS, calls.get());
    }
}

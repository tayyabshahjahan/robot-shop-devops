package com.instana.robotshop.shipping;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import javax.sql.DataSource;

import com.zaxxer.hikari.HikariDataSource;

import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Bean;

/**
 * MySQL connection, configured entirely from the environment.
 *
 *   DB_HOST       default mysql
 *   DB_PORT       default 3306
 *   DB_NAME       default cities
 *   DB_USER       default shipping
 *   DB_AUTH       "password" (default, local compose) or "iam" (RDS IAM auth)
 *   DB_PASSWORD   password mode only, default "secret" (the local seed user)
 *   AWS_REGION    iam mode only; set automatically by EKS for IRSA pods
 *   DB_SSL_MODE   Connector/J sslMode. Default VERIFY_IDENTITY in iam mode
 *                 (RDS requires TLS for IAM auth and the RDS CA bundle is in
 *                 the image's trust store), PREFERRED in password mode.
 *   DB_POOL_SIZE  default 5
 */
@Configuration
public class JpaConfig {
    private static final Logger logger = LoggerFactory.getLogger(JpaConfig.class);

    private static String env(String key, String def) {
        String val = System.getenv(key);
        return (val == null || val.isEmpty()) ? def : val;
    }

    @Bean
    public DataSource getDataSource() {
        String host = env("DB_HOST", "mysql");
        int port = Integer.parseInt(env("DB_PORT", "3306"));
        String name = env("DB_NAME", "cities");
        String user = env("DB_USER", "shipping");
        boolean iam = "iam".equalsIgnoreCase(env("DB_AUTH", "password"));
        String sslMode = env("DB_SSL_MODE", iam ? "VERIFY_IDENTITY" : "PREFERRED");

        String jdbcUrl = String.format("jdbc:mysql://%s:%d/%s?sslMode=%s", host, port, name, sslMode);

        HikariDataSource ds;
        if (iam) {
            ds = new IamAuthDataSource(host, port, env("AWS_REGION", "us-east-1"));
        } else {
            ds = new HikariDataSource();
            ds.setPassword(env("DB_PASSWORD", "secret"));
        }
        ds.setDriverClassName("com.mysql.cj.jdbc.Driver");
        ds.setJdbcUrl(jdbcUrl);
        ds.setUsername(user);
        ds.setPoolName("shipping-db");
        ds.setMaximumPoolSize(Integer.parseInt(env("DB_POOL_SIZE", "5")));

        logger.info("jdbc url {} user {} auth {}", jdbcUrl, user, iam ? "iam" : "password");
        return ds;
    }
}

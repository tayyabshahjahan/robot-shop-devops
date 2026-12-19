package com.instana.robotshop.shipping;

import com.zaxxer.hikari.HikariDataSource;
import com.zaxxer.hikari.util.Credentials;

import software.amazon.awssdk.auth.credentials.AwsCredentialsProvider;
import software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider;
import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.rds.RdsUtilities;
import software.amazon.awssdk.services.rds.model.GenerateAuthenticationTokenRequest;

/**
 * Hikari pool that logs in with a fresh RDS IAM authentication token.
 *
 * HikariCP 7 asks its HikariCredentialsProvider for a username and password
 * each time it opens a physical connection, so every new connection gets a
 * newly signed token. (Older Hikari called getPassword() instead; 7.x no
 * longer does, so overriding that alone silently sends no token.) Tokens are
 * valid for 15 minutes but only checked at connect time, so pooled
 * connections keep working after their token expires.
 *
 * Generating a token is a local SigV4 signature, not an API call. Credentials
 * come from the default chain, which picks up IRSA (AWS_ROLE_ARN plus
 * AWS_WEB_IDENTITY_TOKEN_FILE, injected by EKS) and refreshes them itself.
 */
public class IamAuthDataSource extends HikariDataSource {
    private final RdsUtilities rdsUtilities;
    private final String host;
    private final int port;

    public IamAuthDataSource(String host, int port, String region) {
        this(host, port, region, DefaultCredentialsProvider.create());
    }

    IamAuthDataSource(String host, int port, String region, AwsCredentialsProvider credentials) {
        this.host = host;
        this.port = port;
        this.rdsUtilities = RdsUtilities.builder()
                .region(Region.of(region))
                .credentialsProvider(credentials)
                .build();
        setCredentialsProvider(() -> Credentials.of(getUsername(), token()));
    }

    String token() {
        return rdsUtilities.generateAuthenticationToken(GenerateAuthenticationTokenRequest.builder()
                .hostname(host)
                .port(port)
                .username(getUsername())
                .build());
    }
}

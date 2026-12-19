package com.instana.robotshop.shipping;

import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

import software.amazon.awssdk.auth.credentials.AwsBasicCredentials;
import software.amazon.awssdk.auth.credentials.StaticCredentialsProvider;

/**
 * Token generation is local SigV4 signing, so it can be tested without AWS.
 * This also proves the AWS SDK runs on the Java 8 runtime the image uses.
 */
class IamAuthDataSourceTest {

    @Test
    void passwordIsASignedRdsConnectToken() {
        IamAuthDataSource ds = new IamAuthDataSource(
                "db.example.us-east-1.rds.amazonaws.com", 3306, "us-east-1",
                StaticCredentialsProvider.create(AwsBasicCredentials.create("AKIATESTTEST", "secret")));
        ds.setUsername("shipping_svc");

        String token = ds.getPassword();

        assertTrue(token.startsWith("db.example.us-east-1.rds.amazonaws.com:3306/?"), token);
        assertTrue(token.contains("Action=connect"), token);
        assertTrue(token.contains("DBUser=shipping_svc"), token);
        assertTrue(token.contains("X-Amz-Signature="), token);
        assertTrue(token.contains("X-Amz-Expires=900"), token);
        ds.close();
    }
}

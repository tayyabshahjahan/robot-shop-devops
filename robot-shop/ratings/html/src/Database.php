<?php

declare(strict_types=1);

namespace Instana\RobotShop\Ratings;

use Aws\Credentials\CredentialProvider;
use Aws\Rds\AuthTokenGenerator;
use PDO;
use PDOException;
use Psr\Log\LoggerAwareInterface;
use Psr\Log\LoggerAwareTrait;

/**
 * Opens the MySQL connection, with either a static password (local compose) or
 * an RDS IAM authentication token (EKS, via IRSA).
 *
 * IAM tokens are valid for 15 minutes. PHP keeps no state between requests, so
 * without a cache every request would ask STS for credentials and sign a new
 * token. The token is cached in APCu (shared by all Apache workers) for 10
 * minutes, safely inside its lifetime. Without APCu it still works, just slower.
 */
final class Database implements LoggerAwareInterface
{
    use LoggerAwareTrait;

    private const TOKEN_CACHE_KEY = 'ratings.rds_iam_token';
    private const TOKEN_CACHE_SECONDS = 600;

    public function __construct(
        private string $host,
        private int $port,
        private string $name,
        private string $user,
        private string $auth,
        private string $password,
        private string $region,
        private string $sslCa,
    ) {
    }

    public function getConnection(): PDO
    {
        $dsn = sprintf('mysql:host=%s;port=%d;dbname=%s;charset=utf8mb4', $this->host, $this->port, $this->name);

        $opt = [
            PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
            PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
            PDO::ATTR_EMULATE_PREPARES => false,
        ];
        if ('' !== $this->sslCa) {
            // RDS requires TLS for IAM auth; verify the server against the RDS CA bundle.
            $opt[PDO::MYSQL_ATTR_SSL_CA] = $this->sslCa;
            $opt[PDO::MYSQL_ATTR_SSL_VERIFY_SERVER_CERT] = true;
        }

        $password = 'iam' === $this->auth ? $this->iamToken() : $this->password;

        try {
            return new PDO($dsn, $this->user, $password, $opt);
        } catch (PDOException $e) {
            $this->logger->error('Database error '.$e->getMessage());
            // Rethrow: the original returned null here, which violated the
            // PDO return type and surfaced as an unrelated TypeError.
            throw $e;
        }
    }

    private function iamToken(): string
    {
        $useApcu = function_exists('apcu_enabled') && apcu_enabled();
        if ($useApcu) {
            $token = apcu_fetch(self::TOKEN_CACHE_KEY, $found);
            if ($found) {
                return $token;
            }
        }

        $generator = new AuthTokenGenerator(CredentialProvider::defaultProvider());
        $token = $generator->createToken(sprintf('%s:%d', $this->host, $this->port), $this->region, $this->user);

        if ($useApcu) {
            apcu_store(self::TOKEN_CACHE_KEY, $token, self::TOKEN_CACHE_SECONDS);
        }

        return $token;
    }
}

#
# Ratings — PHP / Symfony 5.4 on Apache
#
# Moved from php:7.4-apache (Debian 11, PHP EOL) to php:8.3-apache (Debian 13 "trixie") because apt-get can no longer
# fetch packages from the Debian 11 security archive (404), so the image would
# not build. Dependencies are pinned in html/composer.lock.
#
FROM php:8.3-apache

# Build-only headers are removed after the extensions compile; libzip is the
# one runtime library the zip extension needs.
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && apt-get install -y --no-install-recommends libzip-dev unzip \
 && docker-php-ext-install pdo_mysql opcache zip \
 && pecl install apcu \
 && docker-php-ext-enable apcu \
 && apt-get purge -y --auto-remove libzip-dev \
 && apt-get install -y --no-install-recommends libzip5 \
 && rm -rf /var/lib/apt/lists/*

# Production PHP defaults (no display_errors, sane limits).
RUN cp "$PHP_INI_DIR/php.ini-production" "$PHP_INI_DIR/php.ini"

# Production mode by default; debug follows APP_DEBUG (see html/index.php).
ENV APP_ENV=prod

# Amazon RDS CA bundle, used to verify the server when DB_AUTH=iam (TLS is
# mandatory for IAM database authentication). Path is the DB_SSL_CA default.
ADD --chmod=644 https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem /etc/ssl/certs/rds-global-bundle.pem

# Apache: URL rewriting for Symfony routing, and mod_status for metrics.
COPY status.conf /etc/apache2/mods-available/status.conf
RUN a2enmod rewrite status

WORKDIR /var/www/html

COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

# Install dependencies before copying source so code-only changes reuse this layer.
COPY html/composer.json html/composer.lock ./
RUN composer install --no-dev --no-interaction --no-progress --no-scripts --no-autoloader

COPY html/ ./
RUN composer dump-autoload --no-dev --optimize --classmap-authoritative \
 && rm /usr/bin/composer

# Symfony writes only to var/ (cache and logs). Give www-data that directory
# alone, instead of the original `chmod -R 777 /var/www`.
# The explicit chmod matters: files from a Windows build context can arrive
# without the owner write bit (seen as dr-xr-xr-x), and chown alone then leaves
# Symfony failing with "Unable to create the cache directory".
RUN mkdir -p var/cache var/log \
 && chown -R www-data:www-data var \
 && chmod -R u+rwX var

# Run Apache as www-data on 8080 instead of root on 80, like every other
# service. Binding below 1024 is what needs root (or NET_BIND_SERVICE); on 8080
# the container can drop all capabilities. Apache's pid/lock/run directories
# must then be writable by that user.
RUN sed -i 's/^Listen 80$/Listen 8080/' /etc/apache2/ports.conf \
 && sed -i 's/<VirtualHost \*:80>/<VirtualHost *:8080>/' /etc/apache2/sites-available/000-default.conf \
 && grep -q '^Listen 8080$' /etc/apache2/ports.conf \
 && grep -q '<VirtualHost \*:8080>' /etc/apache2/sites-available/000-default.conf \
 && chown -R www-data:www-data /var/run/apache2 /var/lock/apache2 /var/log/apache2

USER www-data
EXPOSE 8080

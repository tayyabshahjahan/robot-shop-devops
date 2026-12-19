<?php

declare(strict_types=1);

require __DIR__.'/vendor/autoload.php';

use Instana\RobotShop\Ratings\Kernel;
use Symfony\Component\HttpFoundation\Request;

$env = getenv('APP_ENV') ?: 'dev';
// Debug mode renders full stack traces in error responses. The original forced
// it on everywhere; now it follows APP_DEBUG, defaulting to on only outside prod.
$debug = false !== getenv('APP_DEBUG') ? filter_var(getenv('APP_DEBUG'), FILTER_VALIDATE_BOOLEAN) : 'prod' !== $env;
$kernel = new Kernel($env, $debug);
$request = Request::createFromGlobals();
$response = $kernel->handle($request);
$response->send();
$kernel->terminate($request, $response);

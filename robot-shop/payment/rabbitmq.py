import json
import os
import ssl
import time

import pika


def _env_bool(name, default='false'):
    return os.getenv(name, default).strip().lower() in ('1', 'true', 'yes')


class PublishError(Exception):
    """The order could not be handed to the broker after all retries."""


class Publisher:
    """Publishes orders to RabbitMQ for dispatch to consume.

    Configuration (environment):
      AMQP_HOST              broker hostname                    (default: rabbitmq)
      AMQP_TLS               true for AMQPS, e.g. Amazon MQ     (default: false)
      AMQP_PORT              broker port                        (default: 5671 with TLS, else 5672)
      AMQP_USER / AMQP_PASS  broker credentials                 (default: guest/guest, local only)
      AMQP_VHOST             virtual host                       (default: /)
      AMQP_PUBLISH_ATTEMPTS  attempts before giving up          (default: 3)

    Delivery guarantees:
      - Publisher confirms: publish() only returns once the broker has accepted
        the message, so "returned without error" means "the order is queued".
      - mandatory=True: if no queue is bound, the broker returns the message
        and publish() fails instead of the order silently vanishing.
      - delivery_mode=2 (persistent) on a durable queue: survives a broker restart.
      - The queue and binding are declared here as well as in dispatch, so orders
        are kept even while dispatch is scaled to zero (KEDA) and has never run.
    """

    EXCHANGE = 'robot-shop'
    TYPE = 'direct'
    QUEUE = 'orders'
    ROUTING_KEY = 'orders'

    def __init__(self, logger):
        self._logger = logger

        host = os.getenv('AMQP_HOST', 'rabbitmq')
        use_tls = _env_bool('AMQP_TLS')
        port = int(os.getenv('AMQP_PORT', '5671' if use_tls else '5672'))

        ssl_options = None
        if use_tls:
            # Verifies the broker certificate against the system CA store and
            # checks the hostname. Amazon MQ presents a publicly trusted cert.
            ssl_options = pika.SSLOptions(ssl.create_default_context(), server_hostname=host)

        self._params = pika.ConnectionParameters(
            host=host,
            port=port,
            virtual_host=os.getenv('AMQP_VHOST', '/'),
            credentials=pika.PlainCredentials(
                os.getenv('AMQP_USER', 'guest'),
                os.getenv('AMQP_PASS', 'guest')),
            ssl_options=ssl_options,
            heartbeat=30,
            blocked_connection_timeout=10,
            connection_attempts=1,
            socket_timeout=5,
        )
        self._attempts = max(1, int(os.getenv('AMQP_PUBLISH_ATTEMPTS', '3')))
        self._conn = None
        self._channel = None
        self._logger.info('AMQP target {}:{} tls={}'.format(host, port, use_tls))

    def _connect(self):
        if self._conn and self._conn.is_open and self._channel and self._channel.is_open:
            return
        self._reset()
        self._conn = pika.BlockingConnection(self._params)
        self._channel = self._conn.channel()
        self._channel.exchange_declare(exchange=self.EXCHANGE, exchange_type=self.TYPE, durable=True)
        # Must match dispatch's declaration exactly (durable, no arguments).
        self._channel.queue_declare(queue=self.QUEUE, durable=True)
        self._channel.queue_bind(queue=self.QUEUE, exchange=self.EXCHANGE, routing_key=self.ROUTING_KEY)
        self._channel.confirm_delivery()
        self._logger.info('connected to broker')

    def _reset(self):
        try:
            if self._conn and self._conn.is_open:
                self._conn.close()
        except Exception:
            pass
        self._conn = None
        self._channel = None

    def publish(self, msg, headers):
        """Publish one order. Raises PublishError if every attempt fails."""
        body = json.dumps(msg).encode()
        properties = pika.BasicProperties(
            headers=headers,
            content_type='application/json',
            delivery_mode=2,  # persistent
        )
        last_error = None
        for attempt in range(1, self._attempts + 1):
            try:
                self._connect()
                self._channel.basic_publish(
                    exchange=self.EXCHANGE,
                    routing_key=self.ROUTING_KEY,
                    body=body,
                    properties=properties,
                    mandatory=True)
                self._logger.info('message sent')
                return
            except (pika.exceptions.AMQPError, OSError) as err:
                last_error = err
                self._logger.warning('publish attempt {}/{} failed: {!r}'.format(attempt, self._attempts, err))
                self._reset()
                if attempt < self._attempts:
                    time.sleep(0.5 * 2 ** (attempt - 1))  # 0.5s, 1s, 2s ...
        raise PublishError('order not queued after {} attempts: {!r}'.format(self._attempts, last_error))

    def close(self):
        if self._conn and self._conn.is_open:
            self._logger.info('closing queue connection')
            self._conn.close()

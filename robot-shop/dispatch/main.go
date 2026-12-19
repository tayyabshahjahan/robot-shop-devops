package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math/rand"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	instana "github.com/instana/go-sensor"
	ot "github.com/opentracing/opentracing-go"
	"github.com/opentracing/opentracing-go/ext"
	otlog "github.com/opentracing/opentracing-go/log"
	amqp "github.com/rabbitmq/amqp091-go"
)

const (
	Service    = "dispatch"
	exchange   = "robot-shop"
	queueName  = "orders"
	routingKey = "orders"
)

var (
	errorPercent int

	dataCenters = []string{
		"asia-northeast2",
		"asia-south1",
		"europe-west3",
		"us-east1",
		"us-west1",
	}
)

func getenv(key, def string) string {
	if v, ok := os.LookupEnv(key); ok && v != "" {
		return v
	}
	return def
}

func getenvInt(key string, def int) int {
	if v, err := strconv.Atoi(getenv(key, "")); err == nil {
		return v
	}
	return def
}

// amqpURI builds the broker URI from the environment.
//
//	AMQP_URI               full URI; overrides everything below
//	AMQP_HOST              default rabbitmq
//	AMQP_TLS               true -> amqps:// (Amazon MQ), default false
//	AMQP_PORT              default 5671 with TLS, else 5672
//	AMQP_USER / AMQP_PASS  default guest/guest (local compose only)
//	AMQP_VHOST             default /
//
// Credentials go through url.UserPassword so special characters in the
// password (Amazon MQ passwords may contain # % ! etc.) are escaped correctly.
// With amqps:// the library verifies the broker certificate against the
// system CA store.
func amqpURI() (uri, redacted string) {
	if u := getenv("AMQP_URI", ""); u != "" {
		if parsed, err := url.Parse(u); err == nil {
			return u, parsed.Redacted()
		}
		return u, "(unparseable AMQP_URI)"
	}

	tls := strings.EqualFold(getenv("AMQP_TLS", "false"), "true")
	scheme, port := "amqp", "5672"
	if tls {
		scheme, port = "amqps", "5671"
	}
	u := url.URL{
		Scheme: scheme,
		User:   url.UserPassword(getenv("AMQP_USER", "guest"), getenv("AMQP_PASS", "guest")),
		Host:   getenv("AMQP_HOST", "rabbitmq") + ":" + getenv("AMQP_PORT", port),
		Path:   "/" + url.PathEscape(strings.TrimPrefix(getenv("AMQP_VHOST", "/"), "/")),
	}
	return u.String(), u.Redacted()
}

func getOrderId(order []byte) string {
	var m map[string]interface{}
	if err := json.Unmarshal(order, &m); err == nil {
		if id, ok := m["orderid"].(string); ok {
			return id
		}
	}
	return "unknown"
}

func createSpan(headers amqp.Table, order string) {
	// Only string headers can carry trace context; skip anything else rather
	// than panic on a type assertion.
	carrier := make(ot.TextMapCarrier)
	for k, v := range headers {
		if s, ok := v.(string); ok {
			carrier[k] = s
		}
	}

	log.Printf("order %s\n", order)

	var span ot.Span
	tracer := ot.GlobalTracer()
	spanContext, err := tracer.Extract(ot.HTTPHeaders, carrier)
	if err == nil {
		span = tracer.StartSpan("getOrder", ot.ChildOf(spanContext))
		span.SetTag("datacenter", dataCenters[rand.Intn(len(dataCenters))])
	} else {
		span = tracer.StartSpan("getOrder")
	}

	span.SetTag(string(ext.SpanKind), ext.SpanKindConsumerEnum)
	span.SetTag(string(ext.MessageBusDestination), exchange)
	span.SetTag("exchange", exchange)
	span.SetTag("sort", "consume")
	span.SetTag("address", "rabbitmq")
	span.SetTag("key", routingKey)
	span.LogFields(otlog.String("orderid", order))
	defer span.Finish()

	time.Sleep(time.Duration(42+rand.Int63n(42)) * time.Millisecond)
	if rand.Intn(100) < errorPercent {
		span.SetTag("error", true)
		span.LogFields(
			otlog.String("error.kind", "Exception"),
			otlog.String("message", "Failed to dispatch to SOP"))
		log.Println("Span tagged with error")
	}

	processSale(span)
}

func processSale(parentSpan ot.Span) {
	span := ot.GlobalTracer().StartSpan("processSale", ot.ChildOf(parentSpan.Context()))
	defer span.Finish()
	span.SetTag(string(ext.SpanKind), "intermediate")
	span.LogFields(otlog.String("info", "Order sent for processing"))
	time.Sleep(time.Duration(42+rand.Int63n(42)) * time.Millisecond)
}

// consume runs one connection's lifetime: connect, declare topology, process
// orders until the connection or channel drops, then return the reason.
//
// Messages are acknowledged only AFTER processing (autoAck=false). With the
// original autoAck=true, an order was removed from the queue the moment it was
// delivered, so a crash or a Spot reclaim mid-processing lost it. Now an
// unacknowledged order is redelivered to another consumer.
func consume(uri string, workers int) error {
	conn, err := amqp.DialConfig(uri, amqp.Config{Heartbeat: 10 * time.Second, Locale: "en_US"})
	if err != nil {
		return fmt.Errorf("dial: %w", err)
	}
	defer conn.Close()

	ch, err := conn.Channel()
	if err != nil {
		return fmt.Errorf("channel: %w", err)
	}

	// Idempotent; must match payment's declarations exactly.
	if err := ch.ExchangeDeclare(exchange, "direct", true, false, false, false, nil); err != nil {
		return fmt.Errorf("declare exchange: %w", err)
	}
	if _, err := ch.QueueDeclare(queueName, true, false, false, false, nil); err != nil {
		return fmt.Errorf("declare queue: %w", err)
	}
	if err := ch.QueueBind(queueName, routingKey, exchange, false, nil); err != nil {
		return fmt.Errorf("bind queue: %w", err)
	}

	// Per-consumer prefetch (global=false). Global QoS was removed in RabbitMQ 4.
	if err := ch.Qos(workers, 0, false); err != nil {
		return fmt.Errorf("qos: %w", err)
	}

	hostname, _ := os.Hostname()
	msgs, err := ch.Consume(queueName, "dispatch-"+hostname, false, false, false, false, nil)
	if err != nil {
		return fmt.Errorf("consume: %w", err)
	}

	closed := conn.NotifyClose(make(chan *amqp.Error, 1))
	log.Printf("Connected; waiting for messages with %d workers\n", workers)

	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for d := range msgs {
				createSpan(d.Headers, getOrderId(d.Body))
				if err := d.Ack(false); err != nil {
					log.Printf("ack failed (order will be redelivered): %v\n", err)
				}
			}
		}()
	}
	wg.Wait() // returns when the delivery channel closes

	if e, ok := <-closed; ok && e != nil {
		return e
	}
	return errors.New("delivery channel closed")
}

func main() {
	rand.Seed(time.Now().UnixNano())

	ot.InitGlobalTracer(instana.NewTracerWithOptions(&instana.Options{
		Service:           Service,
		LogLevel:          instana.Info,
		EnableAutoProfile: true,
	}))

	errorPercent = getenvInt("DISPATCH_ERROR_PERCENT", 0)
	if errorPercent > 100 {
		errorPercent = 100
	}
	if errorPercent < 0 {
		errorPercent = 0
	}
	log.Printf("Error Percent is %d\n", errorPercent)

	workers := getenvInt("DISPATCH_WORKERS", 10)
	if workers < 1 {
		workers = 1
	}

	uri, redacted := amqpURI()
	for {
		log.Printf("Connecting to %s\n", redacted)
		err := consume(uri, workers)
		log.Printf("Broker connection lost: %v; reconnecting in 2s\n", err)
		time.Sleep(2 * time.Second)
	}
}

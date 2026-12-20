const instana = require('@instana/collector');
// init tracing
// MUST be done before loading anything else!
instana({
    tracing: {
        enabled: true
    }
});

const mongoClient = require('mongodb').MongoClient;
const bodyParser = require('body-parser');
const express = require('express');
const pino = require('pino');
const pinoHttp = require('pino-http');

// pino >= 7 removed useLevelLabels/prettyPrint; this keeps the same
// {"level":"info"} label output.
const logger = pino({
    level: 'info',
    formatters: {
        level: (label) => ({ level: label })
    }
});
const expLogger = pinoHttp({
    logger: logger
});

// MongoDB
var db;
var collection;
var mongoConnected = false;

// Read-through cache for catalogue reads. Products change rarely, and a
// flash sale must not turn every page view into a database query: the free
// MongoDB Atlas tier is capped at 100 operations/second, which 200 shoppers
// exceed several times over. Per pod, in memory, for CACHE_TTL_SECONDS
// (default 30; 0 = off), so a stock or price change shows up within that.
// The promise itself is cached, so concurrent misses share one query; failed
// queries are dropped at once; the number of keys is bounded because sku,
// category and search text come from the URL.
const CACHE_TTL_MS = 1000 * Number(process.env.CACHE_TTL_SECONDS || 30);
const CACHE_MAX_KEYS = 500;
const cache = new Map();
function cached(key, load) {
    if (CACHE_TTL_MS <= 0) return load();
    const now = Date.now();
    const hit = cache.get(key);
    if (hit && hit.expires > now) return hit.value;
    if (cache.size >= CACHE_MAX_KEYS) cache.delete(cache.keys().next().value);
    const value = load();
    cache.set(key, { value, expires: now + CACHE_TTL_MS });
    value.catch(() => cache.delete(key));
    return value;
}

const app = express();

app.use(expLogger);

app.use((req, res, next) => {
    res.set('Timing-Allow-Origin', '*');
    res.set('Access-Control-Allow-Origin', '*');
    next();
});

app.use((req, res, next) => {
    let dcs = [
        "asia-northeast2",
        "asia-south1",
        "europe-west3",
        "us-east1",
        "us-west1"
    ];
    let span = instana.currentSpan();
    span.annotate('custom.sdk.tags.datacenter', dcs[Math.floor(Math.random() * dcs.length)]);

    next();
});

app.use(bodyParser.urlencoded({ extended: true }));
app.use(bodyParser.json());

app.get('/health', (req, res) => {
    var stat = {
        app: 'OK',
        mongo: mongoConnected
    };
    res.json(stat);
});

// Readiness: 503 until the backing store is connected, so Kubernetes routes
// traffic only to pods that can actually serve it. /health stays 200 whenever
// the process is up — it is the liveness check, and restarting a pod because
// its database is unreachable would not fix the database.
app.get('/ready', (req, res) => {
    res.status(mongoConnected ? 200 : 503).json({ mongo: mongoConnected });
});

// all products
app.get('/products', (req, res) => {
    if(mongoConnected) {
        cached('products', () => collection.find({}).toArray()).then((products) => {
            res.json(products);
        }).catch((e) => {
            req.log.error('ERROR', e);
            res.status(500).send(e);
        });
    } else {
        req.log.error('database not available');
        res.status(500).send('database not avaiable');
    }
});

// product by SKU
app.get('/product/:sku', (req, res) => {
    if(mongoConnected) {
        // optionally slow this down
        const delay = process.env.GO_SLOW || 0;
        setTimeout(() => {
        cached('sku:' + req.params.sku, () => collection.findOne({sku: req.params.sku})).then((product) => {
            req.log.info('product', product);
            if(product) {
                res.json(product);
            } else {
                res.status(404).send('SKU not found');
            }
        }).catch((e) => {
            req.log.error('ERROR', e);
            res.status(500).send(e);
        });
        }, delay);
    } else {
        req.log.error('database not available');
        res.status(500).send('database not available');
    }
});

// products in a category
app.get('/products/:cat', (req, res) => {
    if(mongoConnected) {
        cached('cat:' + req.params.cat, () => collection.find({ categories: req.params.cat }).sort({ name: 1 }).toArray()).then((products) => {
            if(products) {
                res.json(products);
            } else {
                res.status(404).send('No products for ' + req.params.cat);
            }
        }).catch((e) => {
            req.log.error('ERROR', e);
            res.status(500).send(e);
        });
    } else {
        req.log.error('database not available');
        res.status(500).send('database not avaiable');
    }
});

// all categories
app.get('/categories', (req, res) => {
    if(mongoConnected) {
        cached('categories', () => collection.distinct('categories')).then((categories) => {
            res.json(categories);
        }).catch((e) => {
            req.log.error('ERROR', e);
            res.status(500).send(e);
        });
    } else {
        req.log.error('database not available');
        res.status(500).send('database not available');
    }
});

// search name and description
app.get('/search/:text', (req, res) => {
    if(mongoConnected) {
        cached('search:' + req.params.text, () => collection.find({ '$text': { '$search': req.params.text }}).toArray()).then((hits) => {
            res.json(hits);
        }).catch((e) => {
            req.log.error('ERROR', e);
            res.status(500).send(e);
        });
    } else {
        req.log.error('database not available');
        res.status(500).send('database not available');
    }
});

// set up Mongo
function mongoConnect() {
    return new Promise((resolve, reject) => {
        var mongoURL = process.env.MONGO_URL || 'mongodb://mongodb:27017/catalogue';
        // MongoDB driver >= 5 is promise-only (no connect callback).
        mongoClient.connect(mongoURL).then((client) => {
            db = client.db('catalogue');
            collection = db.collection('products');
            resolve('connected');
        }).catch(reject);
    });
}

// mongodb connection retry loop
function mongoLoop() {
    mongoConnect().then((r) => {
        mongoConnected = true;
        logger.info('MongoDB connected');
    }).catch((e) => {
        logger.error('ERROR', e);
        setTimeout(mongoLoop, 2000);
    });
}

mongoLoop();

// fire it up!
const port = process.env.CATALOGUE_SERVER_PORT || '8080';
app.listen(port, () => {
    logger.info('Started on port', port);
});


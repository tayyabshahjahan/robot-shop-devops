"""Flash-sale load test for Robot Shop.

Shoppers follow the frontend's real API calls (same paths as tests/smoke.sh).
Mix, per the requirements: weighted towards catalogue and cart (browsing,
adding to cart), a moderate share of checkouts (payment), and ratings/shipping
only as far as those journeys touch them.

The FlashSale shape drives the run (no fixed user count):
    0 - 1 min    baseline   BASE_USERS  shoppers
    1 - 6 min    flash sale PEAK_USERS  shoppers, arriving within seconds
    6 - 10 min   cool-down  BASE_USERS  shoppers
"""
import os
import random
from urllib.parse import quote

from locust import FastHttpUser, LoadTestShape, between, task

BASE_USERS = int(os.getenv("BASE_USERS", "20"))
PEAK_USERS = int(os.getenv("PEAK_USERS", "200"))
CITIES = ["London", "Manchester", "Leeds", "Bristol", "Glasgow", "Cardiff"]
SEARCH_WORDS = ["robot", "ai", "watson", "cyber", "android"]


class Shopper(FastHttpUser):
    wait_time = between(1, 3)

    def on_start(self):
        self.products = []
        r = self.client.get("/api/catalogue/products")
        if r.status_code == 200:
            everything = r.json()
            self.products = [p for p in everything if p.get("instock", 0) > 0] or everything
        r = self.client.get("/api/user/uniqueid")
        self.uid = r.json()["uuid"] if r.status_code == 200 else f"load-{random.getrandbits(32)}"
        self.in_cart = 0

    def _product(self):
        return random.choice(self.products) if self.products else None

    # ---- browsing: catalogue (the bulk of a flash sale) -------------------
    @task(10)
    def browse_home(self):
        self.client.get("/")
        self.client.get("/api/catalogue/categories")
        self.client.get("/api/catalogue/products")

    @task(4)
    def browse_category(self):
        p = self._product()
        if p and p.get("categories"):
            self.client.get(f"/api/catalogue/products/{quote(p['categories'][0])}",
                            name="/api/catalogue/products/[category]")

    @task(6)
    def view_product(self):
        p = self._product()
        if p:
            self.client.get(f"/api/catalogue/product/{p['sku']}", name="/api/catalogue/product/[sku]")
            # The product page also shows its rating.
            self.client.get(f"/api/ratings/api/fetch/{p['sku']}", name="/api/ratings/api/fetch/[sku]")

    @task(2)
    def search(self):
        self.client.get(f"/api/catalogue/search/{random.choice(SEARCH_WORDS)}",
                        name="/api/catalogue/search/[text]")

    # ---- cart ---------------------------------------------------------------
    @task(8)
    def add_to_cart(self):
        p = self._product()
        if p:
            r = self.client.get(f"/api/cart/add/{self.uid}/{p['sku']}/1", name="/api/cart/add/[id]/[sku]/1")
            if r.status_code == 200:
                self.in_cart += 1

    @task(4)
    def view_cart(self):
        if self.in_cart:
            self.client.get(f"/api/cart/cart/{self.uid}", name="/api/cart/cart/[id]")

    # ---- checkout: shipping (MySQL) then payment (RabbitMQ) -----------------
    @task(2)
    def checkout(self):
        if not self.in_cart:
            return
        r = self.client.get(f"/api/shipping/match/gb/{random.choice(CITIES)}", name="/api/shipping/match/gb/[city]")
        if r.status_code != 200 or not r.json():
            return
        city = r.json()[0]
        r = self.client.get(f"/api/shipping/calc/{city['uuid']}", name="/api/shipping/calc/[city]")
        if r.status_code != 200:
            return
        ship = r.json()
        ship["location"] = f"United Kingdom {city['name']}"
        r = self.client.post(f"/api/shipping/confirm/{self.uid}", json=ship, name="/api/shipping/confirm/[id]")
        if r.status_code != 200:
            return
        r = self.client.post(f"/api/payment/pay/{self.uid}", json=r.json(), name="/api/payment/pay/[id]")
        if r.status_code == 200:
            self.in_cart = 0


class FlashSale(LoadTestShape):
    # (ends at second, users, arrival rate per second)
    stages = [
        (60, BASE_USERS, 5),
        (360, PEAK_USERS, 20),
        (600, BASE_USERS, 20),
    ]

    def tick(self):
        t = self.get_run_time()
        for end, users, rate in self.stages:
            if t < end:
                return users, rate
        return None

"""Forma de carga para la prueba de estrés: sube de a escalones hasta que algo se rompe.

Se suma a locustfile.py y reemplaza el ritmo manual (-u, -r):

  locust -f load-tests/locustfile.py,load-tests/shapes.py --headless -H https://<dominio>

Cada escalón dura STEP_SECONDS y suma STEP_USERS usuarios, hasta MAX_USERS. Con el sistema en una VM de
2 vCPU y 4 GB, el primer síntoma suele ser latencia p95 alta y después 502/504 de NGINX o trabajos
sin procesar en Redis.
"""

import os

from locust import LoadTestShape

STEP_USERS = int(os.environ.get("STEP_USERS", "5"))
STEP_SECONDS = int(os.environ.get("STEP_SECONDS", "60"))
MAX_USERS = int(os.environ.get("MAX_USERS", "40"))


class StepStress(LoadTestShape):
    def tick(self):
        step = int(self.get_run_time() // STEP_SECONDS) + 1
        users = step * STEP_USERS
        if users > MAX_USERS:
            return None  # terminó
        return users, STEP_USERS

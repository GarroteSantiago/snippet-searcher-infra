"""Pruebas de carga y de estrés de Snippet Searcher con Locust (ver README.md).

Tres tipos de usuario, para elegir por nombre en la línea de comandos:

  HealthUser  sin token: /api/health y /api/dependencies. Carga liviana, sirve para ver los checks
              y que New Relic reciba tráfico.
  ApiUser     con token, solo lectura (más un snippet propio para leer): lo que hace un usuario normal.
  StressUser  con token, escribe: crea y edita snippets (cada uno publica trabajos en Redis que
              procesa el Runner) y vuelve a guardar las reglas de lint, que reprocesa todos sus
              snippets de golpe. Sirve para empujar el stream de Redis, las latencias y los errores.

El token es un JWT válido de la API: TOKEN=... (con el login local, dev/token.sh alice).
"""

import logging
import os
import uuid

from locust import HttpUser, between, events, task

TOKEN = os.environ.get("TOKEN", "")
PS_VERSION = os.environ.get("PS_VERSION", "1.1")
CODE = 'let name: string = "load";\nprintln(name);\n'


def auth_headers() -> dict:
    return {"Authorization": f"Bearer {TOKEN}"}


@events.init.add_listener
def warn_without_token(environment, **_):
    if not TOKEN:
        logging.warning("Sin TOKEN solo corre HealthUser: ApiUser y StressUser necesitan un JWT (TOKEN=...)")


class HealthUser(HttpUser):
    """Sin token."""

    wait_time = between(0.5, 1.5)
    weight = 1

    @task(3)
    def health(self):
        self.client.get("/api/health", name="/api/health")

    @task(1)
    def dependencies(self):
        # 503 es una respuesta válida (algo está caído): se cuenta como fallo para verlo en el reporte
        self.client.get("/api/dependencies", name="/api/dependencies")


class AuthedUser(HttpUser):
    """Base de los usuarios con token. No se usa sola."""

    abstract = True

    def on_start(self):
        if not TOKEN:
            raise SystemExit("Falta TOKEN: un JWT válido (con el login local, dev/token.sh alice)")
        self.client.headers.update(auth_headers())
        self.snippet_ids: list[str] = []

    def create_snippet(self, prefix: str) -> str | None:
        body = {
            "name": f"{prefix}-{uuid.uuid4().hex[:8]}",
            "description": "creado por la prueba de carga",
            "language": "printscript",
            "version": PS_VERSION,
            "extension": "ps",
            "content": CODE,
        }
        with self.client.post("/api/snippets", json=body, name="POST /api/snippets", catch_response=True) as r:
            if r.status_code == 201:
                snippet_id = r.json()["id"]
                self.snippet_ids.append(snippet_id)
                return snippet_id
            r.failure(f"crear snippet: {r.status_code} {r.text[:200]}")
            return None

    def on_stop(self):
        # No dejar los snippets de la prueba en el sistema
        for snippet_id in self.snippet_ids:
            self.client.delete(f"/api/snippets/{snippet_id}", name="DELETE /api/snippets/[id]")


class ApiUser(AuthedUser):
    """Un usuario normal: mira su lista, abre un snippet, ve sus tests y las reglas."""

    wait_time = between(1, 3)
    weight = 3 if TOKEN else 0  # sin token no se usa

    def on_start(self):
        super().on_start()
        self.create_snippet("carga-lectura")

    @task(5)
    def list_snippets(self):
        self.client.get("/api/snippets?page=0&page_size=10", name="GET /api/snippets")

    @task(3)
    def get_snippet(self):
        if self.snippet_ids:
            self.client.get(f"/api/snippets/{self.snippet_ids[0]}", name="GET /api/snippets/[id]")

    @task(2)
    def list_tests(self):
        if self.snippet_ids:
            self.client.get(f"/api/snippets/{self.snippet_ids[0]}/tests", name="GET /api/snippets/[id]/tests")

    @task(1)
    def rules(self):
        self.client.get("/api/rules/lint", name="GET /api/rules/[type]")

    @task(1)
    def languages(self):
        self.client.get("/api/languages", name="GET /api/languages")


class StressUser(AuthedUser):
    """Escribe sin descanso: cada acción publica trabajos en Redis que procesa el Runner."""

    wait_time = between(0.1, 0.5)
    weight = 1 if TOKEN else 0  # sin token no se usa

    @task(4)
    def create(self):
        self.create_snippet("carga-estres")

    @task(3)
    def update_content(self):
        # Cambiar el contenido publica LINT, FORMAT y un TEST por cada test del snippet
        if not self.snippet_ids:
            self.create_snippet("carga-estres")
            return
        snippet_id = self.snippet_ids[-1]
        content = CODE + f"println({uuid.uuid4().int % 1000});\n"
        self.client.put(f"/api/snippets/{snippet_id}", json={"content": content}, name="PUT /api/snippets/[id]")

    @task(1)
    def resave_lint_rules(self):
        # Guardar las reglas reprocesa todos los snippets del usuario: un pico de trabajos
        with self.client.get("/api/rules/lint", name="GET /api/rules/[type]", catch_response=True) as r:
            if r.status_code != 200:
                r.failure(f"reglas: {r.status_code}")
                return
            rules = r.json()
        self.client.put("/api/rules/lint", json=rules, name="PUT /api/rules/[type]")

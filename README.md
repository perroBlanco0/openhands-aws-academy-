# 🦾 OpenHands en AWS Academy — sin pagar un centavo

> ¿Devin te queda corto por los límites de uso? Levantá tu propio agente de
> coding autónomo (open source, con la misma esencia) en una EC2 gratis del
> **AWS Academy Learner Lab**, con un solo comando.

Un único script (`aws-openhand-automatico.sh`) que crea todo lo necesario y
te deja **[OpenHands / Agent Canvas](https://github.com/All-Hands-AI/OpenHands)**
corriendo y listo para usar en menos de 8 minutos.

```bash
./aws-openhand-automatico.sh deploy
```

Eso es todo. Sin CloudFormation, sin Terraform, sin clickear en la consola.

---

## ✨ Por qué existe esto

Los agentes de coding tipo Devin son geniales hasta que te chocás con el
límite de uso del plan. Este proyecto nace de esa frustración: si ya tenés
créditos de **AWS Academy Learner Lab** (los que te da la universidad),
¿por qué no usarlos para correr tu propio agente, con el LLM que quieras
(gratis o barato), en vez de esperar a que se resetee una cuota?

Dos formas de acceder a la UI:

- 🔒 **Túnel SSH** (por defecto): `http://localhost:8000/canvas`, nada
  expuesto a internet.
- 🌐 **IP pública**: `PUBLIC=1 ./aws-openhand-automatico.sh deploy` o
  `./aws-openhand-automatico.sh public-on` → `http://IP_PUBLICA:8080/canvas`,
  con el puerto 8080 abierto **solo a tu IP**.

## 🚀 Qué hace `deploy`

1. Valida tus credenciales temporales del lab.
2. Crea el key pair `openhands-key` (PEM en `~/.ssh/openhands-key.pem`).
3. Crea el security group `openhands-sg` con **SSH abierto solo a tu IP
   pública**.
4. Busca la última AMI de Ubuntu 24.04 y lanza una `t3.medium` con disco
   gp3 de 40 GB.
5. Por `user-data` instala Docker y crea el servicio `openhands.service`,
   que corre `ghcr.io/openhands/agent-canvas` en `127.0.0.1:8000` (y en
   `0.0.0.0:8080` si `PUBLIC=1`).
6. Espera a que la UI responda e imprime los pasos siguientes.

## 🧰 Requisitos en tu PC

- `aws` CLI (v1 o v2), `ssh`, `curl`, `bash`
  (Windows: usar Git Bash o WSL — probado y funcionando en ambos).

## 🔑 Credenciales del Learner Lab

En el lab: **AWS Details → AWS CLI → Show** y pegá el bloque en
`~/.aws/credentials`:

```ini
[default]
aws_access_key_id=...
aws_secret_access_key=...
aws_session_token=...
region=us-east-1
```

Caducan al terminar/reiniciar la sesión del lab (~4 h). Cuando expiren,
volvés a pegarlas y los comandos siguen funcionando (la instancia sigue
existiendo).

## 📋 Uso

```bash
chmod +x aws-openhand-automatico.sh

./aws-openhand-automatico.sh deploy      # crear todo (5-8 min)
./aws-openhand-automatico.sh tunnel      # túnel SSH -> http://localhost:8000/canvas
./aws-openhand-automatico.sh status      # id / estado / IP
./aws-openhand-automatico.sh logs        # log de bootstrap + journalctl del servicio
./aws-openhand-automatico.sh ssh         # shell en la instancia
./aws-openhand-automatico.sh public-on   # expone http://IP:8080/canvas (abre 8080 a tu IP)
./aws-openhand-automatico.sh public-off  # cierra el 8080 y vuelve a solo-túnel
./aws-openhand-automatico.sh key         # API key de acceso a la UI
./aws-openhand-automatico.sh url         # URL actual de la UI
./aws-openhand-automatico.sh allow-ip    # re-habilita SSH/8080 si cambió tu IP pública
./aws-openhand-automatico.sh stop        # apagar (no gasta créditos de cómputo)
./aws-openhand-automatico.sh start       # encender de nuevo (la IP pública cambia)
./aws-openhand-automatico.sh destroy     # terminar instancia + borrar security group
```

Entrá a la UI y en **Settings** configurá tu proveedor de LLM con tu API
key. Con una key gratuita de Google AI Studio, el modelo probado y
funcionando es `gemini-flash-latest` (`gemini-2.5-flash` devuelve 404 "no
longer available to new users" en keys nuevas). También funcionan (vía
LiteLLM, configurando `base_url` custom en Settings → Advanced)
proveedores compatibles con la API de OpenAI como **DeepSeek** o **Kimi
(Moonshot AI)**. **Amazon Bedrock no sirve**: el Learner Lab niega
`bedrock:InvokeModel` por policy.

El agente corre dentro del contenedor y sus proyectos quedan en
`/home/ubuntu/projects` de la EC2.

## ⚙️ Variables opcionales

| Variable | Default | Para qué |
|---|---|---|
| `AWS_REGION` | `us-east-1` | región (Learner Lab soporta us-east-1 / us-west-2) |
| `INSTANCE_TYPE` | `t3.medium` | Learner Lab permite hasta `t3.large` |
| `VOLUME_SIZE` | `40` | GiB del disco raíz |
| `NAME` | `openhands` | prefijo de los recursos (permite varios despliegues) |
| `KEY_NAME` / `KEY_FILE` | `openhands-key` / `~/.ssh/openhands-key.pem` | usar el `vockey` del lab: `KEY_NAME=vockey KEY_FILE=./labsuser.pem` |
| `CANVAS_IMAGE` | `ghcr.io/openhands/agent-canvas:1.6.1` | fijar otra versión |
| `LOCAL_PORT` | `8000` | puerto local del túnel |
| `PUBLIC` | `0` | `1` = expone `http://IP:8080/canvas` |
| `OPEN_TO_WORLD` | `0` | `1` = abre 22/8080 a `0.0.0.0/0` (**no recomendado**, ver abajo) |

Ejemplo: `INSTANCE_TYPE=t3.large VOLUME_SIZE=60 ./aws-openhand-automatico.sh deploy`

## 📝 Notas del Learner Lab

- El lab **apaga las instancias** al cerrar la sesión; usá `start` +
  `tunnel` para retomar.
- No se pueden crear roles IAM: el script usa `LabInstanceProfile` si
  existe.
- Presupuesto limitado (~$50): una `t3.medium` ≈ $0.0416/h. Usá `stop` o
  `destroy` cuando termines.
- Si quisieras exponerlo con dominio + TLS, seguí `docs/SELF_HOSTING.md`
  de OpenHands (nginx + Let's Encrypt + `LOCAL_BACKEND_API_KEY`).

## 🛡️ Seguridad del modo IP pública (importante)

En `agent-canvas:1.6.1` el puerto público (8080, `--auth-required`)
muestra una pantalla de API key, pero **el backend no la valida**:
verificado que `curl http://IP:8080/api/settings` responde `200` sin
ninguna key. Es decir, la protección real es el **security group** (8080
solo desde tu IP). Por eso:

- no uses `OPEN_TO_WORLD=1` con `PUBLIC=1`;
- cerrá el puerto cuando termines (`public-off`), y recordá que el agente
  ejecuta comandos arbitrarios en la EC2, con sus credenciales.

Si necesitás acceso desde varias redes, lo correcto es poner nginx + TLS +
`auth_basic` delante, o quedarse con el túnel SSH.

## 🤝 Contribuciones

¿Lo probaste en otra región, con otro proveedor de LLM, o encontraste un
bug? Los PRs y issues son bienvenidos.

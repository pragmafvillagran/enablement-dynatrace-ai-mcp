# App en Kubernetes (Docker Desktop)

Despliegue de la app RAG en el Kubernetes de Docker Desktop (kubeadm, un nodo), con las etiquetas de release que usa Dynatrace.

## Requisitos

- Kubernetes de Docker Desktop activo (`kubectl config current-context` = `docker-desktop`).
- WSL2 con cgroup v2 (Kubernetes 1.36 no arranca con cgroup v1).
- Ollama corriendo en Windows: los pods lo alcanzan en `http://host.docker.internal:11434`.
- `.env` en la raíz del repo: el script crea el Secret `ai-chat-env` desde ahí (sin `DT_SDLC_TOKEN`).

## Uso

```powershell
docker compose down                                   # libera el puerto 8000 y evita mezclar telemetría
.\deliver\scripts\deploy-k8s.ps1                      # primer despliegue (última imagen local)
.\deliver\scripts\deploy-k8s.ps1 -Bump minor -Fault latencia
.\deliver\scripts\generate-traffic.ps1 -Minutes 3
.\deliver\scripts\deploy-k8s.ps1 -Rollback            # kubectl rollout undo
```

La app queda en http://localhost:8000 (Service LoadBalancer). Requiere que la app de Docker Compose esté detenida (`docker compose down`), porque usan el mismo puerto.

## Diferencias con deploy-local.ps1 (Docker Compose)

| | Docker Compose | Kubernetes |
|---|---|---|
| Estrategia | Recreate (corte de unos segundos) | RollingUpdate sin corte (`maxUnavailable: 0`) |
| Rollback | Redesplegar la versión anterior del historial local | `kubectl rollout undo` (revisión anterior del Deployment) |
| Retención de imágenes | Últimas N versiones (`-Keep`) | Las imágenes de las revisiones que guarda Kubernetes (`revisionHistoryLimit: 3`) |
| Versión para Dynatrace | OpenTelemetry (`service.version`) | OpenTelemetry + etiquetas del pod + `DT_RELEASE_*` |

## Etiquetas de release (pod template)

| Etiqueta | Equivale a |
|---|---|
| `app.kubernetes.io/version` | `DT_RELEASE_VERSION` |
| `app.kubernetes.io/part-of` | `DT_RELEASE_PRODUCT` |
| `dynatrace-release-stage` | `DT_RELEASE_STAGE` |

Para que Dynatrace las use se necesita el Dynatrace Operator (0.10.0+) con el feature flag `feature.dynatrace.com/label-version-detection=true` en el DynaKube.

## Requisito en el tenant: New Kubernetes experience

Sin esto, el cluster no aparece en la app Kubernetes ni se crean en Smartscape las entidades `K8S_DEPLOYMENT`/`K8S_POD`, y el tile **K8s Workloads** de Release Monitoring queda vacío:

1. Dynatrace > Settings > Cloud and virtualization > **Kubernetes app** > activar **New Kubernetes experience**.
2. Reiniciar el pod de monitoreo para que tome la configuración: `kubectl delete pod -n dynatrace docker-desktop-demo-kubemon-0`.
3. Verificar en sus logs `kubernetesAppEnabled=true` y `kubernetesSmartscapeEnabled=true`:

```powershell
kubectl logs -n dynatrace docker-desktop-demo-kubemon-0 -c kubemon | Select-String "kubernetesAppEnabled"
```

(La anotación `feature.dynatrace.com/k8s-app-enabled` del DynaKube está deprecada: no usarla.)

## Comandos útiles

```powershell
kubectl get pods -n ai-chat -L app.kubernetes.io/version
kubectl rollout history deployment/funcionario-rag -n ai-chat
kubectl logs -n ai-chat deploy/funcionario-rag --tail 50
```

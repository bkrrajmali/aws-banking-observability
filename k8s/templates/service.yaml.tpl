# Rendered once per service by scripts/03-deploy-k8s.sh -> build/k8s/20-${SVC}.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${SVC}
  namespace: banking
  labels: { app: ${SVC}, app.kubernetes.io/part-of: banking-checkout, tier: ${TIER} }
spec:
  replicas: ${REPLICAS}
  revisionHistoryLimit: 3
  selector:
    matchLabels: { app: ${SVC} }
  strategy:
    type: RollingUpdate
    rollingUpdate: { maxUnavailable: 0, maxSurge: 1 }
  template:
    metadata:
      labels: { app: ${SVC}, app.kubernetes.io/part-of: banking-checkout, tier: ${TIER} }
      annotations:
        # CloudWatch Observability add-on injects ADOT Python auto-instrumentation:
        # Application Signals metrics + X-Ray traces, no code changes.
        instrumentation.opentelemetry.io/inject-python: "true"
    spec:
      serviceAccountName: ${SVC}
      terminationGracePeriodSeconds: 20
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        seccompProfile: { type: RuntimeDefault }
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector: { matchLabels: { app: ${SVC} } }
      containers:
        - name: ${SVC}
          image: ${IMAGE}
          ports: [{ name: http, containerPort: 8080 }]
          envFrom: [{ configMapRef: { name: banking-config } }]
          env:
            - { name: APP_SERVICE, value: "${SVC}" }
            - { name: OTEL_SERVICE_NAME, value: "${SVC}" }
            - { name: DB_USER, value: "${DB_USER}" }
          readinessProbe:
            httpGet: { path: /healthz, port: http }
            periodSeconds: 5
            failureThreshold: 3
          livenessProbe:
            httpGet: { path: /healthz, port: http }
            initialDelaySeconds: 10
            periodSeconds: 10
            failureThreshold: 3
          resources:
            requests: { cpu: 50m, memory: 160Mi }
            limits: { cpu: 500m, memory: 384Mi }
          securityContext:
            allowPrivilegeEscalation: false
            capabilities: { drop: ["ALL"] }
---
apiVersion: v1
kind: Service
metadata:
  name: ${SVC}
  namespace: banking
  labels: { app: ${SVC}, app.kubernetes.io/part-of: banking-checkout }
spec:
  type: ClusterIP # private only; reach the gateway with kubectl port-forward
  selector: { app: ${SVC} }
  ports: [{ name: http, port: 80, targetPort: http }]

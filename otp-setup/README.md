# OTP backend setup

## Prereqs

- Docker + Docker Compose v2
- ~2 GB free disk for data, ~4 GB RAM during graph build

## First run

```bash
chmod +x fetch-data.sh
./fetch-data.sh
docker compose up -d
docker compose logs -f otp   # watch the graph build (~3-8 minutes)
```

When you see `Grizzly server running` in the logs, it's ready.

## Smoke test

```bash
curl -s 'http://localhost:8080/otp/routers/default/index/graphql' \
  -H 'Content-Type: application/json' \
  -d '{
    "query": "query{plan(from:{lat:47.6097,lon:-122.3331},to:{lat:47.6615,lon:-122.3131},transportModes:[{mode:BICYCLE},{mode:TRANSIT}],numItineraries:3){itineraries{duration,walkDistance,legs{mode,from{name},to{name},route{shortName}}}}}"
  }' | jq .
```

(Pike Place Market → U District, bike + transit.)

## Endpoints you'll use

- `POST /otp/routers/default/index/graphql` — the routing API the iOS app calls
- `GET  /otp/routers/default` — router metadata (build time, bounds)
- `GET  /otp/actuators/health` — for health checks

## Updating feeds

Transit schedules change quarterly. Cron this:

```cron
0 4 * * 1 cd /opt/pugetroute/otp-setup && ./fetch-data.sh && \
  rm -f graphs/graph.obj && docker compose restart otp
```

## Shipping to production

1. Put Caddy in front for automatic HTTPS:
   ```caddyfile
   otp.yourdomain.com {
     reverse_proxy localhost:8080
   }
   ```
2. Restrict the GraphQL endpoint with an API key (OTP has no built-in auth — do it at the proxy layer).
3. Rate-limit per IP (Caddy `rate_limit` plugin or Cloudflare).
4. Monitor with the `/otp/actuators/health` endpoint.

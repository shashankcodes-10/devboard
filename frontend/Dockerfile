#-------------------------builder------------------------
FROM dhi.io/node:26-dev AS builder

WORKDIR /app

COPY package*.json ./

RUN npm ci --legacy-peer-deps

COPY . .

RUN npm run build

#--------------------------runner-----------------------
FROM dhi.io/nginx:1-alpine3.23     

COPY --from=builder /app/default.conf /etc/nginx/conf.d/default.conf

COPY --from=builder /app/dist /usr/share/nginx/html

# Unprivileged user (uid 65532 is the non-root user of the hardened nginx image); port 8080 needs no root.
USER 65532:65532

EXPOSE 8080

CMD ["-g","daemon off;"]
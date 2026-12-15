# server 레포 루트에 둘 Dockerfile.
# jar 는 CI(infra backend-deploy.yml)가 ./gradlew build 후 build/app.jar 로 복사해 둔다.
# 로컬 빌드:
#   ./gradlew bootJar && cp build/libs/dopamine-0.0.1-SNAPSHOT.jar build/app.jar
#   docker build -t dopamine-server .
ARG JAVA_VERSION=21
FROM eclipse-temurin:${JAVA_VERSION}-jre

ENV TZ=Asia/Seoul \
    JAVA_OPTS=""

WORKDIR /app

RUN groupadd --system app && useradd --system --gid app app
COPY --chown=app:app build/app.jar app.jar
USER app

EXPOSE 8080

# exec 로 실행해 SIGTERM 이 JVM 에 바로 전달되도록 한다 (graceful shutdown).
ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar /app/app.jar"]

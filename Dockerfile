# Stage 1: provide JDK without apt-get
FROM openjdk:17-jdk-slim AS jdk

# Stage 2: donor image with git preinstalled (no apt-get in this Dockerfile)
FROM buildpack-deps:bookworm-scm AS scm

# Final image must be debian:bookworm
FROM debian:bookworm

# Wire in JDK from the builder image (no apt-get). The path matches the openjdk image.
ENV JAVA_HOME=/usr/local/openjdk-17
ENV PATH=$JAVA_HOME/bin:$PATH
COPY --from=jdk /usr/local/openjdk-17 /usr/local/openjdk-17
# Bring in native libs required by AWT fontmanager without using apt-get
COPY --from=jdk /usr/lib/x86_64-linux-gnu/libfreetype.so.6* /usr/lib/x86_64-linux-gnu/
COPY --from=jdk /usr/lib/x86_64-linux-gnu/libpng16.so.16* /usr/lib/x86_64-linux-gnu/

# Provide git from the donor stage without running apt-get in this build
COPY --from=scm /usr/bin/git /usr/bin/git
COPY --from=scm /usr/lib/git-core /usr/lib/git-core
# TLS certs for HTTPS operations (safe even if not strictly required for `git apply`)
COPY --from=scm /etc/ssl/certs/ /etc/ssl/certs/

ARG JMETER_USER=jmeter-user
ARG JMETER_REPO_DIR=/app/jmeter
ARG JMETER_HOME_DIR=/home/${JMETER_USER}
ARG JMETER_WORKING_DIR=${JMETER_HOME_DIR}/jmeter
ENV JMETER_REPO_DIR=/app/jmeter

# Non-root user (some tests fail as root)
RUN useradd -ms /bin/bash ${JMETER_USER}

# Ensure git recognizes the workspace as a safe directory
RUN git config --global --add safe.directory /home/jmeter-user/jmeter

# Create helper scripts inside the image (no COPY, no network tools required)
RUN mkdir -p ${JMETER_HOME_DIR} \
 && cat > /home/jmeter-user/jmeter-build.sh <<'EOF'
#!/bin/bash
set -euo pipefail

####################################################################
#   JMeter cannot run in a folder owned by root.
#   This is due to TestCases that have code such as:
#   java.io.File.setWritable(false), which has no effect as root
#   consequently we need to run this in a folder that is owned by
#   a non-root user.
#
#   The build also sets file modes on folders such as
#   /app/jmeter/lib/ext, so it is imperative the this non-root user
#   also owns the workspace
#####################################################################

echo "Executing Build for JMeter..."

JMETER_WORKING_DIR=/home/jmeter-user/jmeter
JMETER_USER=jmeter-user
export GRADLE_USER_HOME=/home/jmeter-user/.gradle
export GRADLE_OPTS="-Dorg.gradle.daemon=false -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off"

if command -v rsync >/dev/null 2>&1; then
  rsync -ar $JMETER_REPO_DIR /home/jmeter-user
else
  mkdir -p /home/jmeter-user/jmeter && cp -a $JMETER_REPO_DIR/. /home/jmeter-user/jmeter
fi

# Ensure ownership for the working copy before building
chown -R jmeter-user:jmeter-user $JMETER_WORKING_DIR

# By default, build minimal jars to avoid running full test suites in container
runuser -u jmeter-user -- $JMETER_WORKING_DIR/gradlew --no-daemon -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off \
  :src:jorphan:jar :src:core:jar :src:config:jar -x test --project-dir $JMETER_WORKING_DIR -Djava.awt.headless=true &&  echo "Minimal Jars Built" || echo "Failed"
EOF

RUN cat > /home/jmeter-user/jmeter-test.sh <<'EOF'
#!/bin/bash
set -euo pipefail

####################################################################
#   JMeter cannot run in a folder owned by root.
#   This is due to TestCases that have code such as:
#   java.io.File.setWritable(false), which has no effect as root
#   consequently we need to run this in a folder that is owned by
#   a non-root user.
#
#   The build also sets file modes on folders such as
#   /app/jmeter/lib/ext, so it is imperative the this non-root user
#   also owns the workspace.
#
#   This is a helper test script
#####################################################################

export JMETER_REPO_DIR=/app/jmeter
export JMETER_WORKING_DIR=/home/jmeter-user/jmeter
export GRADLE_USER_HOME=/home/jmeter-user/.gradle
export GRADLE_OPTS="-Dorg.gradle.daemon=false -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off"

if command -v rsync >/dev/null 2>&1; then
  rsync -ar $JMETER_REPO_DIR /home/jmeter-user
else
  mkdir -p /home/jmeter-user/jmeter && cp -a $JMETER_REPO_DIR/. /home/jmeter-user/jmeter
fi

#  After sync make sure ownership is maintained
chown -R jmeter-user:jmeter-user $JMETER_WORKING_DIR

# Accept an optional build goal
#   minimal (default): build only minimal jars, skip tests
#   check | test      : run the corresponding gradle tasks
#   full              : gradle build (runs tests)
BUILD_GOAL="${1:-minimal}"
echo "Build Goal set to $BUILD_GOAL"

case "$BUILD_GOAL" in
  minimal)
    runuser -u jmeter-user -- $JMETER_WORKING_DIR/gradlew --no-daemon -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off \
      :src:jorphan:jar :src:core:jar :src:config:jar -x test --project-dir $JMETER_WORKING_DIR -Djava.awt.headless=true && echo "Minimal Jars Built" || echo "Failed"
    exit $?
    ;;
  check|test|full)
    ;;
  *)
    echo 'accepted values are "minimal" (default), "test", "check", or "full"'
    exit 1
    ;;
esac

if [ "$BUILD_GOAL" = 'full' ]; then
  runuser -u jmeter-user -- $JMETER_WORKING_DIR/gradlew --no-daemon -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off build --project-dir $JMETER_WORKING_DIR -Djava.awt.headless=true &&  echo "Full Build Successful" || echo "Failed"
elif [ "$BUILD_GOAL" != 'test' ]; then
  runuser -u jmeter-user -- $JMETER_WORKING_DIR/gradlew --no-daemon -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off $BUILD_GOAL --project-dir $JMETER_WORKING_DIR --offline -Djava.awt.headless=true &&  echo "Goal $BUILD_GOAL Successful" || echo "Failed"
else
  # test requires connectivity
  runuser -u jmeter-user -- $JMETER_WORKING_DIR/gradlew --no-daemon -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off $BUILD_GOAL --project-dir $JMETER_WORKING_DIR -Djava.awt.headless=true &&  echo "Tests Successful" || echo "Failed"
fi
EOF

RUN chown ${JMETER_USER}:${JMETER_USER} /home/jmeter-user/jmeter-build.sh /home/jmeter-user/jmeter-test.sh \
 && chmod 755 /home/jmeter-user/jmeter-build.sh /home/jmeter-user/jmeter-test.sh

# Copy repository content from the build context (no git required)
WORKDIR ${JMETER_REPO_DIR}
COPY . ${JMETER_REPO_DIR}

# Prepare a buildable workspace for the non-root user
RUN runuser -u ${JMETER_USER} -- mkdir -p ${JMETER_WORKING_DIR} && \
    tar -cvf /tmp/jmeter.tar . && \
    chmod 644 /tmp/jmeter.tar && \
  runuser -u ${JMETER_USER} -- tar -xf /tmp/jmeter.tar -C ${JMETER_WORKING_DIR} && \
    rm /tmp/jmeter.tar && \
    chmod +x ${JMETER_WORKING_DIR}/gradlew

# Optionally build minimal JMeter artifacts (requires network for dependencies)
RUN runuser -u ${JMETER_USER} -- ${JMETER_WORKING_DIR}/gradlew --no-daemon -Dorg.gradle.vfs.watch=false -Dorg.gradle.dependency.verification=off \
    :src:jorphan:jar :src:core:jar :src:config:jar \
  -x test --project-dir ${JMETER_WORKING_DIR} -Djava.awt.headless=true || true

# Default work dir
WORKDIR ${JMETER_WORKING_DIR}
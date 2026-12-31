# Runs Munky's room server on a hosting service. The service picks the port with $PORT.
FROM debian:bookworm-slim

ARG GODOT=4.8-stable
RUN apt-get update \
	&& apt-get install -y --no-install-recommends ca-certificates wget unzip libfontconfig1 \
	&& wget -q "https://github.com/godotengine/godot/releases/download/${GODOT}/Godot_v${GODOT}_linux.x86_64.zip" -O /tmp/godot.zip \
	&& unzip -q /tmp/godot.zip -d /tmp \
	&& mv "/tmp/Godot_v${GODOT}_linux.x86_64" /usr/local/bin/godot \
	&& rm /tmp/godot.zip \
	&& useradd --create-home munky

WORKDIR /home/munky/server
COPY --chown=munky project.godot server.gd ./
USER munky
CMD ["godot", "--headless", "--path", ".", "--script", "res://server.gd", "--", "--bind=0.0.0.0"]

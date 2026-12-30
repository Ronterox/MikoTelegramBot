FROM rust:1.91 AS transcriber

# Telegram's speech model: only the code and the models Miko uses, at a fixed commit
ARG TINYASR=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
WORKDIR /build/tinyasr
RUN git init -q \
 && git remote add origin https://github.com/dkaraush/tinyasr \
 && git sparse-checkout set --no-cone /src/ /Cargo.toml /README.md \
      /models/en-es-it-pt.tzf.gz /models/tinylid.bin.gz /models/silero_vad.onnx.gz \
 && git fetch -q --depth 1 --filter=blob:none origin $TINYASR \
 && git checkout -q FETCH_HEAD \
 && gunzip models/*.gz

COPY transcribe /build/transcribe
RUN cd /build/transcribe && cargo build --release --locked

FROM ruby:3.4.7

RUN apt-get update && apt-get install -y git git-extras git-crypt ffmpeg
WORKDIR /app

COPY --from=transcriber /build/tinyasr/models /opt/tinyasr
COPY --from=transcriber /build/transcribe/target/release/miko-transcribe /usr/local/bin/

COPY Gemfile Gemfile.lock ./

RUN bundle install

COPY . .

ENV GIT_SSH_COMMAND="ssh -i /run/anx_deploy_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/app/known_hosts"

CMD ["ruby", "bot.rb"]

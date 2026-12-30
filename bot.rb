#!/usr/bin/env ruby
require 'telegram/bot'
require_relative 'fun'
require_relative 'miko'

$stdout.sync = true

puts "Telegram bot gem version: #{Telegram::Bot::VERSION}"
puts "Using API_TOKEN that ends with ...#{ENV['API_TOKEN'][-10..]}"

def check_command(command)
  return unless `which #{command}`.empty?

  puts "Requires #{command} to be installed"
  exit 1
end

requirements = %w[git-magic ffmpeg miko-transcribe]
requirements.each { |command| check_command(command) }

`git config --global --replace-all safe.directory /app/ANX`
`git config --global user.email "miko@mikop.com"`
`git config --global user.name "Miko Itself"`
# The deploy key works over SSH, while the notes folder keeps its https remote for use outside Miko
`git config --global url."git@github.com:".insteadOf https://github.com/`

notes_folder = '/app/ANX'
puts "Writing notes to folder #{notes_folder}"

owner_id = Integer(ENV.fetch('OWNER_ID'))
saved_notes = {}
messages_count = 0
pushed = true
running = true

Telegram::Bot::Client.run(ENV['API_TOKEN']) do |bot|
  puts 'Bot started!'

  Signal.trap('INT') do
    running = false
    bot.stop
  end

  commands = { comprar: 'What is left to buy', links: 'Your links in groups, or /links word to search',
               recap: 'Your last 7 days', gacha: 'Pull a random old note' }
  begin
    bot.api.set_my_commands(commands: commands.map { |command, description| { command:, description: } }.to_json)
  rescue Faraday::Error, Telegram::Bot::Exceptions::ResponseError => e
    puts "Could not set the command menu: #{Miko.redact(e.message)}"
  end

  shopping_buttons = lambda do |entries|
    Telegram::Bot::Types::InlineKeyboardMarkup.new(inline_keyboard: entries.map do |entry|
      [Telegram::Bot::Types::InlineKeyboardButton.new(text: "#{entry['done'] ? '✅' : '⬜'} #{Fun.shorten(entry['item'], 50)}", callback_data: "buy:#{entry['id']}")]
    end)
  end

  # Sunday evening recap; the date is stored so a restart doesn't send it twice
  Thread.new do
    loop do
      sleep 60
      now = Time.now
      next unless now.sunday? && now.hour >= 20 && Fun.load(notes_folder, 'recap') != [now.to_date.to_s]

      bot.api.send_message(chat_id: owner_id, text: Fun.recap(Fun.notes(notes_folder)))
      Fun.store(notes_folder, 'recap', [now.to_date.to_s])
    rescue StandardError => e
      puts "Recap error: #{Miko.redact(e.message)}"
    end
  end

  handle = lambda do |message|
    if message.is_a?(Telegram::Bot::Types::CallbackQuery)
      next unless message.from.id == owner_id && (id = message.data.to_s[/\Abuy:(\d+)\z/, 1])

      list = Fun.tick(notes_folder, id.to_i)
      shown = message.message.reply_markup.inline_keyboard.flatten.map { |button| button.callback_data[/\d+/].to_i }
      bot.api.edit_message_reply_markup(chat_id: message.message.chat.id, message_id: message.message.message_id,
                                        reply_markup: shopping_buttons.(list.select { |entry| shown.include?(entry['id']) }))
      # Last, because Telegram refuses it for taps that arrive late
      bot.api.answer_callback_query(callback_query_id: message.id)
      next
    end

    next unless message.respond_to?(:chat)
    next puts("Ignoring a message from #{message.from&.id.inspect}") unless message.from&.id == owner_id

    id = message.chat.id
    say = ->(text, **options) { Miko.split(text).each { |part| bot.api.send_message(chat_id: id, text: part, **options) } }

    name = [message.from.first_name, message.from.last_name].compact.join(' ')
    text = message.text
    recording = message.voice || message.audio || message.video_note
    # What to answer once the note is safe
    answer = nil

    if recording
      begin
        # After an edit only the caption can be new, so the words heard before are kept
        spoken = saved_notes.dig(message.message_id, 2) if message.edit_date
        unless spoken
          file = bot.api.get_file(file_id: recording.file_id)
          spoken = Miko.transcribe(Miko.download(ENV['API_TOKEN'], file['result']['file_path']))
          spoken = spoken.empty? ? nil : "🎤 #{spoken}"
          answer = spoken || "I didn't hear any words in that one"
        end
      rescue StandardError => e
        puts "Transcription error: #{Miko.redact(e.message)}"
        answer = "I couldn't transcribe that, so the audio isn't in your notes. Send it again?"
      end
      text = [spoken, message.caption].compact.join("\n") if spoken || message.caption
    elsif text.nil?
      text = message.caption
      answer = text ? 'I kept the caption, but I can only keep text and audio' : 'I can only keep text and audio for now'
    end

    user_message = "> #{name}:\n#{text}"
    puts user_message

    if (command = message.text&.match(%r{\A/(comprar|links|recap|gacha)(?:@\w+)?(?:\s+(.*))?\z}m))
      case command[1]
      when 'comprar'
        Fun.add_shopping(notes_folder, command[2].to_s.lines.map(&:strip).reject(&:empty?).flat_map { |line| Fun.items(line) })
        left = Fun.load(notes_folder, 'shopping').reject { |entry| entry['done'] }.last(50)
        next say.('Nothing to buy 🎉') if left.empty?

        bot.api.send_message(chat_id: id, text: "🛒 #{left.size} left, tap what you got", reply_markup: shopping_buttons.(left))
      when 'links' then say.(Fun.links_reply(notes_folder, command[2].to_s.strip))
      when 'recap' then say.(Fun.recap(Fun.notes(notes_folder)))
      when 'gacha' then say.(Fun.gacha(Fun.notes(notes_folder)) || 'No notes to pull yet')
      end
      next
    end

    if text == '/start'
      say.("Hello #{name}! I'm Miko, is nice to meet you desu")
      next
    elsif message.text&.match?(/\Aanx(?=\s|\z)/i)
      say.(Miko.anx(message.text))
      next
    end

    if text
      path, old = saved_notes[message.message_id]
      unless message.edit_date && path && Miko.replace_note(path, old, user_message)
        path = Miko.save_note(notes_folder, user_message)
      end
      saved_notes[message.message_id] = [path, user_message, spoken]
    end

    say.(answer, reply_to_message_id: message.message_id) if answer
    next unless text

    history = Fun.notes(notes_folder)
    unless message.edit_date
      # Extras: whatever goes wrong here, the note is already saved
      begin
        if (old_note = Fun.echo(text, history))
          say.("💭 You said this on #{old_note.day}:\n#{Fun.shorten(old_note.text)}")
        end
        bought = Fun.add_shopping(notes_folder, Fun.shopping(text))
        say.("🛒 On the list: #{bought.join(', ')}") if bought.any?
        links = Fun.links_in(text)
        Fun.shelve(notes_folder, links) if links.any?
      rescue StandardError => e
        puts "Extras error: #{Miko.redact(e.message)}"
      end
    end

    messages_count += 1
    next unless messages_count % 3 == 1

    was_pushed = pushed
    pushed = Miko.sync(notes_folder)
    say.(Fun.mood(text, history))
    say.("Your notes are saved here, but I can't push them to GitHub. Check my logs?") if was_pushed && !pushed
  rescue Telegram::Bot::Exceptions::ResponseError => e
    puts "Telegram API error: #{Miko.redact(e.message)}"
  rescue StandardError => e
    puts "Unexpected error: #{Miko.redact(e.message)}"
  end

  # Same client on every retry: it remembers which messages were already handled.
  while running
    begin
      bot.listen(&handle)
    rescue Faraday::Error, Telegram::Bot::Exceptions::ResponseError => e
      puts "Connection problem, retrying in 10s: #{e.class}"
      sleep 10
    end
  end
end

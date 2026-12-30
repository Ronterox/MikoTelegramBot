#!/usr/bin/env ruby
require 'telegram/bot'
require_relative 'fun'
require_relative 'miko'
require_relative 'sorter'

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
# Whether each reply to a question named a link, by message
replies = {}
messages_count = 0
pushed = true
running = true
# Messages and the nightly sorting both write to the notes, so they take turns
busy = Mutex.new

Telegram::Bot::Client.run(ENV['API_TOKEN']) do |bot|
  puts 'Bot started!'

  Signal.trap('INT') do
    running = false
    bot.stop
  end

  commands = { comprar: 'What is left to buy', links: 'Your links in groups, or /links word to search',
               recap: 'Your last 7 days', gacha: 'Pull a random old note', sort: 'Tell me where your unsorted notes go and what they link to' }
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

      busy.synchronize do
        bot.api.send_message(chat_id: owner_id, text: Fun.recap(Fun.notes(notes_folder)))
        Fun.store(notes_folder, 'recap', [now.to_date.to_s])
      end
    rescue StandardError => e
      puts "Recap error: #{Miko.redact(e.message)}"
    end
  end

  # "more" goes on to the next waiting note after each answer, "sort" is a single question.
  sort_buttons = lambda do |mode, key, *rows|
    Telegram::Bot::Types::InlineKeyboardMarkup.new(inline_keyboard: rows.map do |row|
      row.map { |text, choice| Telegram::Bot::Types::InlineKeyboardButton.new(text:, callback_data: "#{mode}:#{key}:#{choice}") }
    end)
  end

  # What a message about a note says now, with its buttons: the next question, or where the note goes.
  # elsewhere asks for a home even when the note seems to have one. Choices with "link" belong to the link question.
  status = lambda do |mode, item, elsewhere: false|
    rules = Sorter.rules(notes_folder)
    home, *links = rules.placed(item)
    next ['🗂 Left where it is', sort_buttons.(mode, item.key, [%w[Undo undo]])] if rules.left?(item)

    if links.any?
      back = rules.linked?(item) ? 'unlink' : 'undo'
      next ["🗂 #{home}, linked to #{links.join(', ')}", (sort_buttons.(mode, item.key, [['Undo', back]]) if rules.linked?(item) || rules.answered?(item))]
    end

    stop = mode == 'more' ? [%w[Stop stop]] : []
    if home && !elsewhere
      offers = Sorter.partners(notes_folder, item, home).each_with_index.map { |topic, i| [topic, "link#{i}"] }
      back = rules.answered?(item) ? [%w[Undo linkundo]] : [['Leave it', 'leave'], ['Another topic', 'linkhome']]
      next ["🗂 It goes to #{home}. What should it link to? You can also reply with a topic", sort_buttons.(mode, item.key, *offers.each_slice(2), back + stop)]
    end

    offers = home ? Sorter.guesses(notes_folder, item.subject, 6) - [home] : Sorter.choices(notes_folder, item)
    offers = offers.each_with_index.map { |topic, i| [topic, i] }
    ['🗂 Where does it go? You can also reply with a topic', sort_buttons.(mode, item.key, *offers.each_slice(2), [['Leave it', 'leave'], *stop])]
  end

  ask_next = lambda do |chat_id|
    waiting = Sorter.unsorted(notes_folder)
    next bot.api.send_message(chat_id:, text: 'Everything has a place 🎉') if waiting.empty?

    item = waiting.first
    line, buttons = status.('more', item)
    bot.api.send_message(chat_id:, text: "#{waiting.size} to go. #{item.day}\n\n#{Fun.shorten(item.subject, 1000)}\n\n#{line}", reply_markup: buttons)
  end

  status_line = /(?:\A|\n\n)🗂 [^\n]*\z/
  # Shows in the question what is known after an answer, and carries on when there is more to ask
  settle = lambda do |question, mode, key, kept, **options|
    item = Sorter.find(notes_folder, key)
    line, buttons = item ? status.(mode, item, **options) : ['That note has changed or has moved already']
    begin
      bot.api.edit_message_text(chat_id: question.chat.id, message_id: question.message_id,
                                text: [question.text.sub(status_line, ''), line].reject(&:empty?).join("\n\n"), **(buttons ? { reply_markup: buttons } : {}))
    rescue Telegram::Bot::Exceptions::ResponseError => e
      raise unless e.message.include?('not modified') # a double tap
    end
    ask_next.(question.chat.id) if kept && mode == 'more' && !(item && Sorter.rules(notes_folder).open?(item))
  end

  sort_tap = lambda do |tap, mode, key, choice|
    question = tap.message
    label = question&.reply_markup&.inline_keyboard&.flatten&.find { |button| button.callback_data == tap.data }&.text or next
    typed = label.delete_prefix('➕ ')
    kept = case choice
           when 'stop' then next bot.api.edit_message_reply_markup(chat_id: question.chat.id, message_id: question.message_id)
           when 'linkhome' then next settle.(question, mode, key, false, elsewhere: true)
           when 'leave' then Sorter.answer(notes_folder, key, nil)
           when 'undo', 'linkundo', 'unlink'
             Sorter.public_send(choice == 'unlink' ? :unlink : :undo, notes_folder, key)
             false
           when 'new'
             Sorter.undo(notes_folder, key)
             Sorter.answer(notes_folder, key, typed)
           when 'linknew'
             Sorter.unlink(notes_folder, key)
             Sorter.link(notes_folder, key, typed)
           when /\Alink/ then Sorter.link(notes_folder, key, label)
           else Sorter.answer(notes_folder, key, label)
           end
    settle.(question, mode, key, kept)
  end

  # Every night, once the day's notes are complete. Does nothing until .miko/topics.json exists.
  Thread.new do
    tried = nil
    loop do
      sleep 60
      now = Time.now
      next if now.hour < 4 || tried == now.to_date

      tried = now.to_date
      next if !File.exist?(File.join(notes_folder, '.miko/topics.json')) || Fun.load(notes_folder, 'sorted') == [now.to_date.to_s]

      busy.synchronize do
        Fun.store(notes_folder, 'sorted', [now.to_date.to_s])
        moved = Miko.sync_change(notes_folder, "Miko sorted the notes of #{now.to_date}") { Sorter.run(notes_folder) }
        moved ? puts("Sorted #{moved.size} notes") : raise('GitHub is out of reach, so everything stays as it was until tomorrow')
      end
    rescue StandardError => e
      puts "Sorting error: #{Miko.redact(e.message)}"
      begin
        bot.api.send_message(chat_id: owner_id, text: "I couldn't sort your notes tonight: #{Miko.redact(e.message)[0, 500]}")
      rescue StandardError => failure
        puts "Could not say so either: #{Miko.redact(failure.message)}"
      end
    end
  end

  handle = lambda do |message|
    if message.is_a?(Telegram::Bot::Types::CallbackQuery)
      next unless message.from.id == owner_id

      if (choice = message.data.to_s.match(/\A(sort|more):(\h{10}):(\w+)\z/))
        sort_tap.(message, *choice.captures)
        bot.api.answer_callback_query(callback_query_id: message.id)
        next
      end
      next unless (id = message.data.to_s[/\Abuy:(\d+)\z/, 1])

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

    # A reply to a question names the topic or the link. Another reply, or editing it, changes the last answer.
    question = message.reply_to_message
    asked = question&.reply_markup&.inline_keyboard.to_a.flatten.filter_map { |button| button.callback_data.to_s.match(/\A(sort|more):(\h{10}):(\w+)\z/)&.captures }
    if asked.any? && message.text && !message.text.start_with?('/') && (topic, exists = Sorter.topic_named(notes_folder, message.text))
      mode, key = asked.first
      # By the time a reply is edited, its question can show the next one
      linking = asked.any? { |_, _, choice| choice.include?('link') }
      linking = replies.fetch(message.message_id, linking) if message.edit_date
      replies[message.message_id] = linking
      unless exists
        bot.api.send_message(chat_id: id, text: "You have no note called #{topic}. #{linking ? 'Link it anyway?' : 'Create it?'}", reply_to_message_id: message.message_id,
                             reply_markup: sort_buttons.(mode, key, [["➕ #{topic}", linking ? 'linknew' : 'new'], %w[No stop]]))
        next
      end

      item = Sorter.find(notes_folder, key)
      if linking && item && (home = Sorter.placed(notes_folder, item).first) && Sorter.stem(home) == Sorter.stem(topic)
        next say.("It goes to #{home} already, so the link has to be another one", reply_to_message_id: message.message_id)
      end

      Sorter.public_send(linking ? :unlink : :undo, notes_folder, key)
      next settle.(question, mode, key, Sorter.public_send(linking ? :link : :answer, notes_folder, key, topic))
    end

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

    header = "> #{name}:"
    # A line that starts notes would, inside this one, look like the start of another
    starts = Fun.headers(notes_folder).keys.map { |line| Fun.readable(line) } | [header]
    text = text&.gsub(/^(?=(?:#{Regexp.union(starts).source})$)/, ' ')
    user_message = "#{header}\n#{text}"
    puts user_message

    if (command = message.text&.match(%r{\A/(comprar|links|recap|gacha|sort)(?:@\w+)?(?:\s+(.*))?\z}m))
      case command[1]
      when 'comprar'
        Fun.add_shopping(notes_folder, command[2].to_s.lines.map(&:strip).reject(&:empty?).flat_map { |line| Fun.items(line) })
        left = Fun.load(notes_folder, 'shopping').reject { |entry| entry['done'] }.last(50)
        next say.('Nothing to buy 🎉') if left.empty?

        bot.api.send_message(chat_id: id, text: "🛒 #{left.size} left, tap what you got", reply_markup: shopping_buttons.(left))
      when 'sort' then ask_next.(id)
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
      replaced = message.edit_date && path && Miko.replace_note(path, old, user_message)
      if message.edit_date && path
        begin
          moved = Sorter.edited(notes_folder, Date.parse(path[/chat-(.{10})/, 1]), old.sub(/\A.*\n/, ''), text)
        rescue StandardError => e # saved as a new note below
          puts "Could not edit a sorted note: #{Miko.redact(e.message)}"
        end
      end
      path = Miko.save_note(notes_folder, user_message) unless replaced || moved
      saved_notes[message.message_id] = [path, user_message, spoken]
      begin
        Fun.remember_senders(notes_folder, [header])
      rescue StandardError => e # the note is what matters
        puts "Could not remember the sender: #{Miko.redact(e.message)}"
      end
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

    begin
      # A note that is only links has the shelf already
      if Fun.words(text).any? && File.exist?(File.join(notes_folder, '.miko/topics.json')) && (item = Sorter.waiting(notes_folder, path, text))
        line, buttons = status.('sort', item)
        bot.api.send_message(chat_id: id, text: line, reply_to_message_id: message.message_id, reply_markup: buttons)
      end
    rescue Sorter::Broken => e
      say.(e.message)
    rescue StandardError => e
      puts "Could not ask where a note goes: #{Miko.redact(e.message)}"
    end

    messages_count += 1
    next unless messages_count % 3 == 1

    was_pushed = pushed
    pushed = Miko.sync(notes_folder)
    say.(Fun.mood(text, history))
    say.("Your notes are saved here, but I can't push them to GitHub. Check my logs?") if was_pushed && !pushed
  rescue Sorter::Broken => e
    puts e.message
    bot.api.send_message(chat_id: owner_id, text: e.message)
  rescue Telegram::Bot::Exceptions::ResponseError => e
    puts "Telegram API error: #{Miko.redact(e.message)}"
  rescue StandardError => e
    puts "Unexpected error: #{Miko.redact(e.message)}"
  end

  # Same client on every retry: it remembers which messages were already handled.
  while running
    begin
      bot.listen { |message| busy.synchronize { handle.(message) } }
    rescue Faraday::Error, Telegram::Bot::Exceptions::ResponseError => e
      puts "Connection problem, retrying in 10s: #{e.class}"
      sleep 10
    end
  end
end

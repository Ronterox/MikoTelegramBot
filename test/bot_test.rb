# The conversation about where notes go, with a fake Telegram. Run inside the image, without the notes mounted.
require 'minitest/autorun'
require 'minitest/mock'
require 'telegram/bot'
require_relative '../miko'
require_relative '../sorter'

NOTES = '/app/ANX'.freeze
abort "#{NOTES} exists, and this test would write to it" if File.exist?(NOTES)

class FakeApi
  attr_reader :messages

  def initialize = @messages = {}

  def message(id, text, **rest)
    from = { id: 1, is_bot: false, first_name: 'Me' }
    Telegram::Bot::Types::Message.new(message_id: id, date: 0, chat: { id: 1, type: 'private' }, from:, text:, **rest)
  end

  def send_message(text:, reply_markup: nil, **) = put(1000 + @messages.size, text, reply_markup)
  def edit_message_text(message_id:, text:, reply_markup: nil, **) = put(message_id, text, reply_markup)
  def edit_message_reply_markup(message_id:, reply_markup: nil, **) = put(message_id, @messages[message_id].text, reply_markup)
  def answer_callback_query(**) = nil
  def set_my_commands(**) = nil

  private

  def put(id, text, markup)
    raise 'Telegram refuses empty messages' if text.strip.empty?

    @messages[id] = message(id, text.strip, **(markup ? { reply_markup: markup } : {}))
  end
end

class FakeBot
  attr_reader :api, :handler

  def initialize = @api = FakeApi.new

  def listen(&block)
    @handler = block
    throw :listening
  end
end

ENV['API_TOKEN'] = '0' * 20
ENV['OWNER_ID'] = '1'
BOT = FakeBot.new
Miko.define_singleton_method(:sync) { |*| true }
Telegram::Bot::Client.define_singleton_method(:run) { |*, &block| block.call(BOT) }
FileUtils.mkdir_p(NOTES)
catch(:listening) { load File.expand_path('../bot.rb', __dir__) }

class BotTest < Minitest::Test
  def setup
    FileUtils.rm_rf(Dir.glob("#{NOTES}/{*,.miko}"))
    BOT.api.messages.clear
    %w[Games Kitchen Travel Music].each { |name| File.write("#{NOTES}/#{name}.md", "about #{name}\n") }
    Fun.store(NOTES, 'topics', {})
    @sent = 0
  end

  def test_a_link_is_asked_when_one_topic_is_named
    question = say('a new game')
    assert_match(/goes to Games\. What should it link to/, text(question))
    refute_includes buttons(question).keys, 'Games'
    tap(question, 'Travel')
    assert_equal '🗂 Games, linked to Travel', text(question)
    assert_equal ['Undo'], buttons(question).keys
    assert_equal %w[Games Travel], placed('a new game')
    tap(question, 'Undo')
    assert_match(/What should it link to/, text(question))
  end

  def test_home_then_link_then_back
    question = say('socks')
    assert_match(/Where does it go/, text(question))
    reply(question, 'kitchen')
    assert_match(/goes to Kitchen/, text(question))
    tap(question, 'Games')
    assert_equal %w[Kitchen Games], placed('socks')
    2.times { tap(question, 'Undo') }
    assert_match(/Where does it go/, text(question))
    tap(question, 'Leave it')
    assert_match(/Left where it is/, text(question))
    tap(question, 'Undo')
    assert_match(/Where does it go/, text(question))
  end

  def test_editing_a_reply_corrects_what_that_reply_answered
    question = say('socks')
    answer = reply(question, 'games')
    reply(question, 'kitchen', edits: answer)
    assert_match(/goes to Kitchen/, text(question))
    link = reply(question, '[[Travel]]')
    reply(question, 'music', edits: link)
    assert_equal %w[Kitchen Music], placed('socks')
  end

  def test_another_topic
    question = say('a new game for travel lovers in the kitchen')
    assert_equal %w[Games Kitchen Travel], buttons(question).keys.first(3).sort
    question = say('a new game')
    tap(question, 'Another topic')
    assert_match(/Where does it go/, text(question))
    reply(question, 'Kitchen')
    assert_equal '🗂 Kitchen, linked to Games', text(question)
  end

  def test_the_home_is_no_link_and_new_names_are_confirmed
    question = say('a new game')
    before = File.read(chat)
    reply(question, 'games')
    assert_match(/goes to Games already/, text(BOT.api.messages.keys.last))
    reply(question, 'Chess')
    confirm = BOT.api.messages.keys.last
    tap(confirm, '➕ Chess')
    assert_equal %w[Games Chess], placed('a new game')
    assert_equal before, File.read(chat), 'answers are not notes'
  end

  def test_the_only_topic_still_asks_for_a_link
    %w[Kitchen Travel Music].each { |name| File.delete("#{NOTES}/#{name}.md") }
    question = say('a new game')
    reply(question, 'Chess')
    tap(BOT.api.messages.keys.last, '➕ Chess')
    assert_equal %w[Games Chess], placed('a new game')
  end

  def test_a_picked_home_with_nothing_to_suggest
    %w[Kitchen Travel Music].each { |name| File.delete("#{NOTES}/#{name}.md") }
    question = say('socks')
    reply(question, 'games')
    assert_equal ['Undo'], buttons(question).keys
    reply(question, 'Chess')
    tap(BOT.api.messages.keys.last, '➕ Chess')
    assert_equal %w[Games Chess], placed('socks')
  end

  def test_no_undo_without_an_answer
    Dir.mkdir("#{NOTES}/doing")
    File.write("#{NOTES}/doing/what_was_I_doing.txt_20261227.txt", "26/12/26 10:00:00 ║ play board games @done(27/12/26 11:00:00)\n")
    question = say('/sort')
    File.write("#{NOTES}/Board Games.md", '')
    tap(question, 'Travel')
    assert_match(/Board Games, linked to Games/, text(question))
    assert_nil BOT.api.messages[question].reply_markup
  end

  def test_tasks_are_asked_about_only_in_sort
    Dir.mkdir("#{NOTES}/doing")
    File.write("#{NOTES}/doing/what_was_I_doing.txt_20261227.txt", "26/12/26 10:00:00 ║ play games @done(27/12/26 11:00:00)\n" \
                                                                    "26/12/26 10:00:01 ║ wash socks @done(27/12/26 11:00:00)\n")
    say('games in the kitchen')
    refute(BOT.api.messages.values.any? { |message| message.text.match?(/play games|wash socks/) })
    first = say('/sort')
    assert_match(/\A3 to go/, text(first))
    tap(first, 'Games')
    second = BOT.api.messages.keys.last
    assert_match(/\A2 to go.*wash socks/m, text(second))
    reply(second, 'Kitchen')
    assert_equal second, BOT.api.messages.keys.last, 'the link comes first'
    tap(second, 'Travel')
    third = BOT.api.messages.keys.last
    assert_match(/\A1 to go.*play games.*goes to Games/m, text(third))
    tap(third, 'Stop')
    assert_nil BOT.api.messages[third].reply_markup
  end

  def test_a_double_tap_changes_nothing
    question = say('a new game')
    old = BOT.api.messages[question]
    tap(question, 'Travel')
    tap(question, 'Music', on: old)
    assert_equal %w[Games Travel], placed('a new game')
    assert_equal '🗂 Games, linked to Travel', text(question)
  end

  private

  # Returns the question it led to
  def say(text)
    BOT.handler.call(BOT.api.message(@sent += 1, text))
    BOT.api.messages.select { |_, message| message.text.include?('🗂') }.keys.last
  end

  def reply(question, text, edits: nil)
    id = edits || @sent += 1
    BOT.handler.call(BOT.api.message(id, text, reply_to_message: BOT.api.messages[question], **(edits ? { edit_date: 1 } : {})))
    id
  end

  def tap(id, label, on: BOT.api.messages[id])
    data = on.reply_markup.inline_keyboard.flatten.find { |button| button.text == label }&.callback_data or flunk "no #{label} button"
    BOT.handler.call(Telegram::Bot::Types::CallbackQuery.new(id: '1', from: { id: 1, is_bot: false, first_name: 'Me' }, chat_instance: '1', message: on, data:))
  end

  def text(id) = BOT.api.messages[id].text
  def buttons(id) = BOT.api.messages[id].reply_markup.inline_keyboard.flatten.to_h { |button| [button.text, button.callback_data] }
  def chat = Dir["#{NOTES}/chat-*.md"].first
  def placed(text) = Sorter.placed(NOTES, Sorter.items(NOTES).find { |item| item.text == text })
end

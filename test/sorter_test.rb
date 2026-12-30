# Run inside the image: docker run --rm -v "$PWD/test:/app/test" IMAGE ruby test/sorter_test.rb
require 'minitest/autorun'
require 'minitest/mock'
require 'tmpdir'
require_relative '../miko'
require_relative '../sorter'

class SorterTest < Minitest::Test
  TODAY = Date.new(2026, 12, 29)
  CHAT = 'chat-2026-12-27.md'.freeze
  DONE = 'doing/what_was_I_doing.txt_20261227.txt'.freeze
  ACTIVE = 'doing/what_was_I_doing.txt'.freeze

  def setup
    @dir = Dir.mktmpdir
    Dir.mkdir(path('doing'))
    put 'Games.md', "# Games\nmine"
    put 'Café.md', "Hola [[Kitchen]]\n"
    put 'Gardening.md', ''
    put 'Today.md', ''
    put CHAT, "> Me:\nA new game for me\n\n> Me:\nReceta de arroz\n\ncon pollo\n\n> Me:\ntoday\n\n"
    put DONE, "26/12/26 10:00:00 ║ bot:water the plants @done(27/12/26 11:00:00)\n26/12/26 10:00:01 ║ nothing known @done(27/12/26 11:00:00)\n"
    put ACTIVE, "26/12/26 10:00:02 ║ games:finished @done(27/12/26 11:00:00)\n26/12/26 10:00:03 ║ games:open\n"
    settings
  end

  def teardown = FileUtils.rm_rf(@dir)

  def test_notes_and_archived_tasks_move_to_their_topics
    active = get(ACTIVE)
    assert_equal 2, Sorter.run(@dir, TODAY).first.size
    assert_match(/\A# Games\nmine\n\n## Sorted by Miko\n\n> 2026-12-27\n\nA new game for me\n\n\^miko-\h{10}\n\z/, get('Games.md'))
    assert_includes get('Gardening.md'), '26/12/26 10:00:00 ║ bot:water the plants @done(27/12/26 11:00:00)'
    assert_equal "> Me:\nReceta de arroz\n\ncon pollo\n\n> Me:\ntoday\n\n", get(CHAT)
    assert_equal "26/12/26 10:00:01 ║ nothing known @done(27/12/26 11:00:00)\n", get(DONE)
    assert_equal active, get(ACTIVE)
  end

  def test_a_second_run_changes_nothing_and_new_notes_are_picked_up
    Sorter.run(@dir, TODAY)
    before = everything
    assert_equal [[], []], Sorter.run(@dir, TODAY)
    assert_equal before, everything
    put 'Games.md', "#{get('Games.md')}\n# My own ending\n"
    put 'chat-2026-12-28.md', "> Me:\nmore games\n\n"
    Sorter.run(@dir, TODAY)
    assert_match(/for me.*more games\n\n\^miko-\h{10}\n\n# My own ending\n\z/m, get('Games.md'))
    refute File.exist?(path('chat-2026-12-28.md'))
  end

  def test_files_of_today_stay
    put 'chat-2026-12-29.md', "> Me:\ngames\n\n"
    put 'doing/what_was_I_doing.txt_20261229.txt', "29/12/26 10:00:00 ║ games:x @done(29/12/26 11:00:00)\n"
    assert_equal 2, Sorter.run(@dir, TODAY).first.size
  end

  def test_stopping_at_any_write_and_starting_again_ends_the_same
    source = Dir.mktmpdir
    FileUtils.cp_r("#{@dir}/.", source)
    Sorter.run(@dir, TODAY)
    clean = everything
    write = Sorter.method(:write)
    stops = (0..3).count do |allowed|
      FileUtils.rm_rf(Dir.glob("#{@dir}/{*,.miko}"))
      FileUtils.cp_r("#{source}/.", @dir)
      stopped = false
      Sorter.stub(:write, ->(*args) { (allowed -= 1).negative? ? raise(Interrupt) : write.(*args) }) do
        Sorter.run(@dir, TODAY)
      rescue Interrupt
        stopped = true
      end
      Sorter.run(@dir, TODAY)
      assert_equal clean, everything
      stopped
    end
    assert_equal 4, stops
  ensure
    FileUtils.rm_rf(source)
  end

  def test_the_same_note_twice_on_a_day_is_kept_twice
    put CHAT, "> Me:\ngames\n\n> Me:\ngames\n\n"
    Sorter.run(@dir, TODAY)
    assert_equal 2, get('Games.md').scan(/^games$/).size
  end

  def test_an_answer_files_the_note_and_teaches_its_words
    note = Sorter.unsorted(@dir).find { |item| item.text.start_with?('Receta') }
    assert Sorter.answer(@dir, note.key, 'Kitchen')
    refute Sorter.answer(@dir, note.key, 'Games')
    Sorter.run(@dir, TODAY)
    assert_includes get('Kitchen.md'), "Receta de arroz\n\ncon pollo"
    assert_equal 'Kitchen', Sorter.guesses(@dir, 'arroz blanco').first
    put 'chat-2026-12-28.md', "> Me:\narroz blanco\n\n> Me:\notro arroz\n\n"
    first, second = Sorter.items(@dir).select { |item| item.text.include?('arroz') }
    assert_empty Sorter.rules(@dir).for(second)
    Sorter.answer(@dir, first.key, 'Kitchen')
    assert_equal ['Kitchen'], Sorter.rules(@dir).for(second)
    assert_equal first.key, Sorter.undo(@dir, first.key).key
    assert_empty Sorter.rules(@dir).for(second)
  end

  def test_the_owner_picks_when_a_chat_note_has_several_topics
    put CHAT, "> Me:\ngames for cafe\n\n"
    note = Sorter.waiting(@dir, path(CHAT), 'games for cafe')
    assert_equal %w[Games Café], Sorter.choices(@dir, note)
    Sorter.run(@dir, TODAY)
    assert_equal "> Me:\ngames for cafe\n\n", get(CHAT)
    Sorter.answer(@dir, note.key, 'Café')
    Sorter.run(@dir, TODAY)
    assert_includes get('Café.md'), "> 2026-12-27 · [[Games]]\n\ngames for cafe\n\n^miko-"
  end

  def test_a_quoted_name_stays_inside_its_note
    text = "look at this games quote\n\n> John said:\ngames are art"
    put CHAT, "> Me:\n#{text}\n\n> Me:\nnext\n\n"
    assert_equal [text, 'next'], Fun.notes(@dir).map(&:text)
    Sorter.run(@dir, TODAY)
    assert_includes get('Games.md'), "\n\n#{text}\n\n^miko-"
    assert_equal "> Me:\nnext\n\n", get(CHAT)
  end

  def test_bytes_windows_lines_and_indents_survive
    File.binwrite(path(CHAT), "> Me:\r\n    games \xE9\r\n\r\n> Me:\r\nzzz\xE9\r\n\r\n".b)
    Sorter.run(@dir, TODAY)
    assert_includes File.binread(path('Games.md')), "> 2026-12-27\n\n    games \xE9\n\n^miko-".b
    assert_includes File.binread(path(CHAT)), "zzz\xE9\r\n\r\n".b
  end

  def test_same_question_twice_needs_one_answer
    put CHAT, "> Me:\nbuy socks\n\n> Me:\nbuy socks\n\n"
    Sorter.answer(@dir, Sorter.unsorted(@dir).first.key, 'Games')
    Sorter.run(@dir, TODAY)
    assert_equal 2, get('Games.md').scan(/^buy socks$/).size
  end

  def test_an_impossible_date_is_skipped
    put DONE, "31/02/26 10:00:00 ║ games:x @done(27/12/26 11:00:00)\n"
    assert_equal 1, Sorter.run(@dir, TODAY).first.size
    assert_includes get(DONE), '31/02/26'
  end

  def test_a_broken_settings_file_moves_nothing
    chat = get(CHAT)
    put '.miko/topics.json', '{"quiet": ["x",]}'
    assert_raises(Sorter::Broken) { Sorter.run(@dir, TODAY) }
    assert_equal chat, get(CHAT)
  end

  def test_two_sender_names_across_files
    put 'chat-2026-12-26.md', "> Old Name:\ngames one\n\n"
    put CHAT, "> Me:\ngames two\n\n> Old Name:\ngames three\n\n"
    Sorter.run(@dir, TODAY)
    refute File.exist?(path(CHAT))
    assert_equal [[], []], Sorter.run(@dir, TODAY)
    assert_equal 3, get('Games.md').scan(/^games (one|two|three)$/).size
    put CHAT, "> Me:\nx\n\n> Old Name:\ny\n\n"
    assert_equal %w[x y], Fun.notes(@dir).last(2).map(&:text)
    Fun.remember_senders(@dir, ['> Né:'])
    put CHAT, "> Me:\nx\n\n> Né:\ny\n\n"
    assert_equal %w[x y], Sorter.items(@dir).select { |item| item.kind == :chat }.map(&:text)
    put '.miko/senders.json', ''
    assert_equal 1, Sorter.items(@dir).count { |item| item.kind == :chat }
    Fun.remember_senders(@dir, ['> Né:'])
    assert_equal ['> Né:'], Fun.senders(@dir)
  end

  def test_names_that_differ_in_capitals_are_one_topic
    put 'cooking.md', 'x'
    put 'Links.md', '[[Cooking]] [[Rice]]'
    Dir.mkdir(path('food'))
    put 'food/rice.md', 'x'
    assert_equal ['cooking'], Sorter.topics(@dir).grep(/cooking/i)
    put CHAT, "> Me:\ncooking tonight\n\n> Me:\nrice tonight\n\n"
    Sorter.run(@dir, TODAY)
    assert_includes get('cooking.md'), 'cooking tonight'
    assert_includes get('food/rice.md'), 'rice tonight'
  end

  def test_settings_of_the_wrong_kind_are_explained
    put '.miko/topics.json', '{"quiet": null}'
    assert_match(/"quiet" should be a list/, assert_raises(Sorter::Broken) { Sorter.settings(@dir) }.message)
    put '.miko/topics.json', '[]'
    assert_raises(Sorter::Broken) { Sorter.settings(@dir) }
  end

  def test_quiet_names_ignore_capitals_and_accents
    put CHAT, "> Me:\nhola cafe\n\n"
    Fun.store(@dir, 'topics', { 'quiet' => ['CAFE'] })
    assert_empty Sorter.rules(@dir).for(Sorter.items(@dir).first)
  end

  def test_an_edit_on_a_windows_page
    put CHAT, "> Me:\ngames\n\nayer \\n comí\n\n"
    Sorter.run(@dir, TODAY)
    put 'Games.md', get('Games.md').gsub("\n", "\r\n")
    assert Sorter.edited(@dir, Date.new(2026, 12, 27), "games\n\nayer \\n comí", 'games hoy')
    assert_includes get('Games.md'), 'games hoy'
    refute_includes get('Games.md'), 'ayer'
  end

  def test_agent_instructions_are_no_home
    Dir.mkdir(path('tips'))
    put 'tips/CLAUDE.md', 'be nice'
    put 'tips/Rust.md', 'x'
    put 'Links.md', '[[Claude]] [[Rust]] [[CLAUDE]]'
    put CHAT, "> Me:\nask claude\n\n> Me:\nrust is nice\n\n"
    assert_equal ['Claude', true], Sorter.topic_named(@dir, 'CLAUDE')
    assert_nil Sorter.topic_named(@dir, 'AGENTS')
    Sorter.run(@dir, TODAY)
    assert_equal 'be nice', get('tips/CLAUDE.md')
    refute File.exist?(path('CLAUDE.md'))
    assert_includes get('Claude.md'), 'ask claude'
    assert_includes get('tips/Rust.md'), 'rust is nice'
  end

  def test_other_repos_and_skipped_paths_are_no_home
    FileUtils.mkdir_p(path('Ideas/.git'))
    Dir.mkdir(path('old'))
    put 'Ideas/Cooking.md', 'x'
    put 'old/Cooking.md', 'x'
    Fun.store(@dir, 'topics', { 'skip' => ['old/'] })
    refute_includes Sorter.homes(@dir).keys, 'Cooking'
  end

  def test_leave_it_is_not_asked_again
    note = Sorter.unsorted(@dir).first
    Sorter.answer(@dir, note.key, nil)
    refute_includes Sorter.unsorted(@dir).map(&:key), note.key
    Sorter.run(@dir, TODAY)
    assert_includes Sorter.items(@dir).map(&:key), note.key
  end

  def test_an_edit_reaches_a_moved_note
    Sorter.run(@dir, TODAY)
    assert Sorter.edited(@dir, Date.new(2026, 12, 27), 'A new game for me', 'A better game')
    assert_includes get('Games.md'), "\n\nA better game\n\n^miko-"
    assert Sorter.edited(@dir, Date.new(2026, 12, 27), 'A better game', 'The best game')
    assert_equal 1, get('Games.md').scan(/^\^miko-/).size
    assert_includes get('Games.md'), "\n\nThe best game\n\n^miko-"
    refute Sorter.edited(@dir, Date.new(2026, 12, 27), 'never said', 'x')
  end

  def test_typed_topics
    assert_equal ['Café', true], Sorter.topic_named(@dir, 'cafe')
    assert_equal ['Recetas', false], Sorter.topic_named(@dir, 'Recetas')
    ['../x', 'miko links', 'chat-2026-12-27', '.hidden', "two\nlines", 'a|b', 'x' * 61].each { |bad| assert_nil Sorter.topic_named(@dir, bad) }
  end

  def test_other_features_still_see_moved_notes
    before = Fun.notes(@dir).map(&:to_a)
    Sorter.run(@dir, TODAY)
    assert_equal before.sort_by(&:last), Fun.notes(@dir).map(&:to_a).sort_by(&:last)
  end

  def test_a_failed_push_takes_back_only_the_sorting
    env = { 'GIT_AUTHOR_NAME' => 't', 'GIT_AUTHOR_EMAIL' => 't', 'GIT_COMMITTER_NAME' => 't', 'GIT_COMMITTER_EMAIL' => 't' }.each { |name, value| ENV[name] = value }
    remote, other = Array.new(2) { Dir.mktmpdir }
    git = ->(*args, in_: @dir) { system('git', *args, chdir: in_, out: File::NULL, err: File::NULL) }
    git.('init', '-q', '--bare', '-b', 'master', in_: remote)
    [%w[init -q -b master], %w[add -A], %w[commit -qm x], ['remote', 'add', 'origin', remote], %w[push -qu origin master]].each { |args| assert git.(*args) }
    git.('clone', '-q', remote, other)
    before = everything
    syncs = 0
    sync = lambda do |*|
      next true if (syncs += 1) == 1

      # A note written meanwhile, a change from the other PC, and then no connection for the push
      put('Mine.md', 'written meanwhile')
      File.write(File.join(other, 'Theirs.md'), 'theirs')
      [%w[add -A], %w[commit -qm theirs], %w[push -q]].each { |args| git.(*args, in_: other) }
      [%w[add -A], %w[commit -qm mine], %w[pull -q --rebase]].each { |args| assert git.(*args) }
      false
    end
    Miko.stub(:sync, sync) { assert_nil Miko.sync_change(@dir, 'sorted') { Sorter.run(@dir, TODAY) } }
    assert_equal before.merge('Mine.md' => 'written meanwhile', 'Theirs.md' => 'theirs'), everything
  ensure
    env&.each_key { |name| ENV.delete(name) }
    [remote, other].compact.each { |dir| FileUtils.rm_rf(dir) }
  end

  private

  def path(name) = File.join(@dir, name)
  def get(name) = File.read(path(name))
  def put(name, text) = File.write(path(name), text)
  def settings = Fun.store(@dir, 'topics', { 'quiet' => ['Today'], 'prefixes' => { 'bot' => 'Gardening' } })
  def everything = Dir.glob('**/*', base: @dir).select { |name| File.file?(path(name)) }.to_h { |name| [name, get(name)] }
end

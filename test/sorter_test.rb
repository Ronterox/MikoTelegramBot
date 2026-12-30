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
    assert_equal 2, sort.first.size
    assert_match(/\A# Games\nmine\n\n## Sorted by Miko\n\n> 2026-12-27 · \[\[Kitchen\]\]\n\nA new game for me\n\n\^miko-\h{10}\n\z/, get('Games.md'))
    assert_includes get('Gardening.md'), '26/12/26 10:00:00 ║ bot:water the plants @done(27/12/26 11:00:00)'
    assert_equal "> Me:\nReceta de arroz\n\ncon pollo\n\n> Me:\ntoday\n\n", get(CHAT)
    assert_equal "26/12/26 10:00:01 ║ nothing known @done(27/12/26 11:00:00)\n", get(DONE)
    assert_equal active, get(ACTIVE)
  end

  def test_a_second_run_changes_nothing_and_new_notes_are_picked_up
    sort
    before = everything
    assert_equal [[], []], sort
    assert_equal before, everything
    put 'Games.md', "#{get('Games.md')}\n# My own ending\n"
    put 'chat-2026-12-28.md', "> Me:\nmore games\n\n"
    sort
    assert_match(/for me.*more games\n\n\^miko-\h{10}\n\n# My own ending\n\z/m, get('Games.md'))
    refute File.exist?(path('chat-2026-12-28.md'))
  end

  def test_files_of_today_stay
    put 'chat-2026-12-29.md', "> Me:\ngames\n\n"
    put 'doing/what_was_I_doing.txt_20261229.txt', "29/12/26 10:00:00 ║ games:x @done(29/12/26 11:00:00)\n"
    assert_equal 2, sort.first.size
  end

  def test_stopping_at_any_write_and_starting_again_ends_the_same
    source = Dir.mktmpdir
    link_all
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
    sort
    assert_equal 2, get('Games.md').scan(/^games$/).size
  end

  def test_an_answer_files_the_note_and_teaches_its_words
    note = Sorter.unsorted(@dir).find { |item| item.text.start_with?('Receta') }
    assert Sorter.answer(@dir, note.key, 'Kitchen')
    refute Sorter.answer(@dir, note.key, 'Games')
    refute Sorter.link(@dir, note.key, 'Kitchen')
    assert Sorter.link(@dir, note.key, 'Games')
    sort
    assert_includes get('Kitchen.md'), "Receta de arroz\n\ncon pollo"
    assert_equal 'Kitchen', Sorter.guesses(@dir, 'arroz blanco').first
    put 'chat-2026-12-28.md', "> Me:\narroz blanco\n\n> Me:\notro arroz\n\n"
    first, second = Sorter.items(@dir).select { |item| item.text.include?('arroz') }
    assert_empty Sorter.placed(@dir, second)
    Sorter.answer(@dir, first.key, 'Kitchen')
    assert_equal ['Kitchen'], Sorter.placed(@dir, second)
    assert_equal first.key, Sorter.undo(@dir, first.key).key
    assert_empty Sorter.placed(@dir, second)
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

  def test_no_note_moves_without_a_link
    before = everything
    game, task = ['A new game', 'bot:water'].map { |text| Sorter.items(@dir).find { |item| item.text.include?(text) } }
    assert_equal [[], []], Sorter.run(@dir, TODAY)
    assert_equal before, everything
    assert_equal game.key, Sorter.waiting(@dir, path(CHAT), 'A new game for me').key
    assert_includes Sorter.unsorted(@dir).map(&:key), task.key
    refute Sorter.link(@dir, game.key, 'games'), 'its own home is no link'
    assert Sorter.link(@dir, game.key, 'Café')
    refute Sorter.link(@dir, game.key, 'Kitchen'), 'it has one'
    assert_nil Sorter.waiting(@dir, path(CHAT), 'A new game for me')
    Sorter.unlink(@dir, game.key)
    assert Sorter.link(@dir, game.key, 'Kitchen')
    Sorter.run(@dir, TODAY)
    assert_includes get('Games.md'), "> 2026-12-27 · [[Kitchen]]\n\nA new game for me\n"
    assert_includes get(DONE), 'bot:water'
    refute Sorter.link(@dir, game.key, 'Café'), 'it has moved'
  end

  def test_a_task_that_names_two_topics_moves_by_itself
    put DONE, "26/12/26 10:00:00 ║ bot:water for games @done(27/12/26 11:00:00)\n"
    Sorter.run(@dir, TODAY)
    assert_includes get('Gardening.md'), "> 2026-12-26 · [[Games]]\n"
  end

  def test_undoing_the_home_forgets_the_link
    note = Sorter.unsorted(@dir).find { |item| item.text.start_with?('Receta') }
    Sorter.answer(@dir, note.key, 'Kitchen')
    Sorter.link(@dir, note.key, 'Games')
    Sorter.undo(@dir, note.key)
    assert_empty Sorter.placed(@dir, note)
    Sorter.answer(@dir, note.key, 'Kitchen')
    assert_equal ['Kitchen'], Sorter.placed(@dir, note)
  end

  def test_links_offered_share_notes_with_the_home
    put 'Travel.md', "> 2026-12-01 · [[Games]] [[Café]]\n\nchess on the train\n\n^miko-0123456789\n"
    put 'Games.md', "# Games\n\n> 2026-12-01 · [[Zebra]]\n\nx\n\n^miko-0123456780\n\n> 2026-12-02 · [[Zebra]]\n\ny\n\n^miko-0123456781\n"
    note = Sorter.items(@dir).find { |item| item.text.include?('new game') }
    offered = Sorter.partners(@dir, note, 'Games')
    assert_equal %w[Zebra Travel], offered.first(2)
    refute_includes offered, 'Games'
    assert_equal offered.uniq, offered
  end

  def test_an_edit_keeps_the_link
    note = Sorter.items(@dir).find { |item| item.text.include?('new game') }
    Sorter.link(@dir, note.key, 'Café')
    put CHAT, "> Me:\nA newer game\n\n"
    refute Sorter.edited(@dir, note.day, note.text, 'A newer game')
    assert_equal %w[Games Café], Sorter.placed(@dir, Sorter.items(@dir).first)
  end

  def test_a_note_goes_where_the_owner_saw_it_go
    note = Sorter.items(@dir).find { |item| item.text.include?('new game') }
    Sorter.link(@dir, note.key, 'Café')
    put 'New Game.md', ''
    assert_equal ['Games', 'Café', 'New Game'], Sorter.placed(@dir, note)
    put CHAT, "> Me:\nto the kitchen\n\n"
    Sorter.edited(@dir, note.day, note.text, 'to the kitchen')
    assert_equal %w[Games Café Kitchen], Sorter.placed(@dir, Sorter.items(@dir).first)
    Sorter.unlink(@dir, Sorter.items(@dir).first.key)
    assert_equal ['Kitchen'], Sorter.placed(@dir, Sorter.items(@dir).first)
  end

  def test_left_notes_never_move
    put DONE, "26/12/26 10:00:00 ║ bot:water for games @done(27/12/26 11:00:00)\n"
    Sorter.answer(@dir, Sorter.items(@dir).find { |item| item.kind == :task }.key, nil)
    assert_equal [[], []], Sorter.run(@dir, TODAY)
  end

  def test_one_topic_under_two_names_is_no_link
    put 'Links.md', '[[Game]]'
    put DONE, "26/12/26 10:00:00 ║ finished a game @done(27/12/26 11:00:00)\n"
    task = Sorter.items(@dir).find { |item| item.kind == :task }
    assert_equal 1, Sorter.placed(@dir, task).size
    refute Sorter.link(@dir, task.key, 'Game')
    Sorter.answer(@dir, task.key, 'GAMES')
    assert_equal ['GAMES'], Sorter.placed(@dir, task)
    assert_equal %w[bot bot bus boss], %w[Bot Bots Bus Boss].map { |name| Sorter.stem(name) }
    put 'Bot.md', '[[Bots]]'
    put DONE, "26/12/26 10:00:00 ║ fix the bots @done(27/12/26 11:00:00)\n"
    assert_equal 1, Sorter.placed(@dir, Sorter.items(@dir).find { |item| item.kind == :task }).size
  end

  def test_waiting_looks_only_at_its_own_file
    put 'chat-2026-12-28.md', "> Me:\nsocks\n\n"
    assert_nil Sorter.waiting(@dir, path(CHAT), 'socks')
    assert Sorter.waiting(@dir, path('chat-2026-12-28.md'), 'socks')
  end

  def test_unlinking_a_moved_note_changes_nothing
    note = Sorter.items(@dir).find { |item| item.text.include?('new game') }
    sort
    Sorter.unlink(@dir, note.key)
    assert_equal %w[Games Kitchen], Sorter.memory(@dir)['links'][note.key]
  end

  def test_an_identical_note_keeps_its_answers_when_the_other_is_edited
    put CHAT, "> Me:\nsocks\n\n> Me:\nsocks\n\n"
    note = Sorter.items(@dir).first
    Sorter.answer(@dir, note.key, 'Kitchen')
    Sorter.link(@dir, note.key, 'Games')
    put CHAT, "> Me:\nblue socks\n\n> Me:\nsocks\n\n"
    Sorter.edited(@dir, note.day, 'socks', 'blue socks')
    assert_equal [%w[Kitchen Games]] * 2, Sorter.items(@dir).first(2).map { |item| Sorter.placed(@dir, item) }
    assert_equal({ 'Kitchen' => 2 }, Sorter.memory(@dir)['learned'][Fun.words('socks').first])
  end

  def test_a_quoted_name_stays_inside_its_note
    text = "look at this games quote\n\n> John said:\ngames are art"
    put CHAT, "> Me:\n#{text}\n\n> Me:\nnext\n\n"
    assert_equal [text, 'next'], Fun.notes(@dir).map(&:text)
    sort
    assert_includes get('Games.md'), "\n\n#{text}\n\n^miko-"
    assert_equal "> Me:\nnext\n\n", get(CHAT)
  end

  def test_bytes_windows_lines_and_indents_survive
    File.binwrite(path(CHAT), "> Me:\r\n    games \xE9\r\n\r\n> Me:\r\nzzz\xE9\r\n\r\n".b)
    sort
    assert_includes File.binread(path('Games.md')), "> 2026-12-27 · [[Kitchen]]\n\n    games \xE9\n\n^miko-".b
    assert_includes File.binread(path(CHAT)), "zzz\xE9\r\n\r\n".b
  end

  def test_same_question_twice_needs_one_answer
    put CHAT, "> Me:\nbuy socks\n\n> Me:\nbuy socks\n\n"
    Sorter.answer(@dir, Sorter.unsorted(@dir).first.key, 'Games')
    sort
    assert_equal 2, get('Games.md').scan(/^buy socks$/).size
  end

  def test_an_impossible_date_is_skipped
    put DONE, "31/02/26 10:00:00 ║ games:x @done(27/12/26 11:00:00)\n"
    assert_equal 1, sort.first.size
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
    sort
    refute File.exist?(path(CHAT))
    assert_equal [[], []], sort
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
    sort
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
    assert_empty Sorter.placed(@dir, Sorter.items(@dir).first)
  end

  def test_an_edit_on_a_windows_page
    put CHAT, "> Me:\ngames\n\nayer \\n comí\n\n"
    sort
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
    sort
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
    sort
    assert_includes Sorter.items(@dir).map(&:key), note.key
  end

  def test_an_edit_reaches_a_moved_note
    sort
    assert Sorter.edited(@dir, Date.new(2026, 12, 27), 'A new game for me', 'A better game')
    assert_includes get('Games.md'), "\n\nA better game\n\n^miko-"
    assert Sorter.edited(@dir, Date.new(2026, 12, 27), 'A better game', 'The best game')
    assert_equal 1, get('Games.md').scan(/^\^miko-/).size
    assert_includes get('Games.md'), "\n\nThe best game\n\n^miko-"
    refute Sorter.edited(@dir, Date.new(2026, 12, 27), 'never said', 'x')
  end

  def test_typed_topics
    assert_equal ['Café', true], Sorter.topic_named(@dir, 'cafe')
    ['[[Café]]', '[[Café|coffee]]', '[[cafe#Menu]]'].each { |link| assert_equal ['Café', true], Sorter.topic_named(@dir, link) }
    assert_equal ['Recetas', false], Sorter.topic_named(@dir, 'Recetas')
    ['[[Games]] was great, next time I bring [[Kitchen]]', '[[Games]] [[Kitchen]]'].each { |note| assert_nil Sorter.topic_named(@dir, note) }
    ['../x', 'miko links', 'chat-2026-12-27', '.hidden', "two\nlines", 'a|b', 'x' * 61].each { |bad| assert_nil Sorter.topic_named(@dir, bad) }
  end

  def test_other_features_still_see_moved_notes
    before = Fun.notes(@dir).map(&:to_a)
    sort
    assert_equal before.sort_by(&:last), Fun.notes(@dir).map(&:to_a).sort_by(&:last)
  end

  def test_a_failed_push_takes_back_only_the_sorting
    env = { 'GIT_AUTHOR_NAME' => 't', 'GIT_AUTHOR_EMAIL' => 't', 'GIT_COMMITTER_NAME' => 't', 'GIT_COMMITTER_EMAIL' => 't' }.each { |name, value| ENV[name] = value }
    remote, other = Array.new(2) { Dir.mktmpdir }
    git = ->(*args, in_: @dir) { system('git', *args, chdir: in_, out: File::NULL, err: File::NULL) }
    git.('init', '-q', '--bare', '-b', 'master', in_: remote)
    [%w[init -q -b master], %w[add -A], %w[commit -qm x], ['remote', 'add', 'origin', remote], %w[push -qu origin master]].each { |args| assert git.(*args) }
    git.('clone', '-q', remote, other)
    link_all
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

  # The owner's answer to every link question
  def link_all
    Sorter.items(@dir).uniq(&:key).each { |item| Sorter.link(@dir, item.key, 'Kitchen') if Sorter.placed(@dir, item).size == 1 }
  end

  def sort
    link_all
    Sorter.run(@dir, TODAY)
  end

  def path(name) = File.join(@dir, name)
  def get(name) = File.read(path(name))
  def put(name, text) = File.write(path(name), text)
  def settings = Fun.store(@dir, 'topics', { 'quiet' => ['Today'], 'prefixes' => { 'bot' => 'Gardening' } })
  def everything = Dir.glob('**/*', base: @dir).select { |name| File.file?(path(name)) }.to_h { |name| [name, get(name)] }
end

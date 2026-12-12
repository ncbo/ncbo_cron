require_relative 'test_case'
require 'tmpdir'

# The migration is a standalone script; load it without running its command line
load File.expand_path('../bin/migrations/purge_legacy_password_users', __dir__)

class TestPurgeLegacyPasswordUsers < TestCase
  User = LinkedData::Models::User
  # A pre-2013 Java system hash (base64 of a 16-byte salt and a SHA-256 digest)
  LEGACY = 'Pa7ZL/klD1M681Hx+0kZrjVwx5Eq9PsoAtII7XR+xWR0p90lgOE37hzXx1u7WiFF'.freeze

  def setup
    super
    @out = Dir.mktmpdir('purge-legacy')
    @plain = user('lg_plain')
    @with_sub = user('lg_sub')
    @creator = user('lg_project')
    @admin_of = user('lg_ontadmin')
    @github = user('lg_github', githubId: 'gh-1')
    @key_user = user('lg_logkey')
    @name_user = user('lg_logname')
    @modern = user('bcrypt_user', legacy: false)
    @odd = user('odd_hash', hash: 'not-a-real-hash')
    @logged_in = user('lg_login')
    @logged_in.bring_remaining
    @logged_in.lastLoginAt = DateTime.now + 2
    @logged_in.save

    @ontology = LinkedData::Models::Ontology.new(acronym: 'PURGETEST', name: 'Purge test',
                                                 administeredBy: [@admin_of]).save
    LinkedData::Models::Project.new(acronym: 'PURGEPROJ', name: 'Purge project', creator: [@creator],
                                    homePage: RDF::URI('http://example.org/p'), description: 'd').save
    sub = LinkedData::Models::Users::Subscription.new(
      ontology: @ontology, notification_type: LinkedData::Models::Users::NotificationType.find('ALL').first
    ).save
    @with_sub.bring_remaining
    @with_sub.subscription = [sub]
    @with_sub.save
    @subscription_id = sub.id

    @log_users = log_file('users.tsv', 'username', 'lg_logname' => '2019-05-01')
    @log_keys = log_file('apikeys.tsv', 'apikey', @key_user.apikey => '2024-03-02')
  end

  def teardown
    LinkedData::Models::Project.where.all.each(&:delete)
    LinkedData::Models::Ontology.where.all.each(&:delete)
    LinkedData::Models::Users::Subscription.where.all.each(&:delete)
    User.where.all.each(&:delete)
    FileUtils.rm_rf(@out)
    super
  end

  def test_report_keeps_linked_and_active_users_and_changes_nothing
    result = purge.run

    assert_equal %w[lg_plain lg_sub], names(result.targets)
    kept = result.kept.to_h { |u, reasons| [u.username, reasons.join('; ')] }
    assert_equal %w[lg_github lg_login lg_logkey lg_logname lg_ontadmin lg_project], kept.keys.sort
    assert_match(/\Alogin \d{4}-\d{2}-\d{2}\z/, kept['lg_login'])
    assert_match(/Ontology\.administeredBy x1 \(PURGETEST\)/, kept['lg_ontadmin'])
    assert_match(/Project\.creator x1/, kept['lg_project'])
    assert_equal 'GitHub sign-in', kept['lg_github']
    assert_equal 'API use of key until 2024-03-02', kept['lg_logkey']
    assert_equal 'API use as user until 2019-05-01', kept['lg_logname']
    assert_equal %w[odd_hash], names(result.other)
    assert_nil result.backup_path
    assert_equal LEGACY, stored_hash('lg_plain')

    targets_file = File.readlines(result.lists[:targets]).map { |l| l.split("\t").first }
    assert_equal %w[username lg_plain lg_sub], targets_file
  end

  def test_active_since_ignores_older_log_use
    result = purge(active_since: Date.new(2020, 1, 1)).run

    assert_equal %w[lg_logname lg_plain lg_sub], names(result.targets)
  end

  def test_dry_run_changes_nothing
    result = purge(action: 'delete').run

    assert_nil result.backup_path
    refute_nil User.find('lg_plain').first
  end

  def test_disable_locks_out_and_keeps_the_record
    old_key = @plain.apikey
    result = purge(action: 'disable', execute: true).run

    assert_equal %w[lg_plain lg_sub], result.summary[:disabled].sort
    assert_empty result.summary[:failed]
    u = User.find('lg_plain').include(User.attributes(:all)).first
    refute_nil u
    refute_equal old_key, u.apikey
    assert u.passwordHash.to_s.start_with?('$2')
    assert_equal 'lg_plain@example.org', u.email
    assert File.read(result.backup_path).include?(LEGACY)
    assert_equal LEGACY, stored_hash('lg_project'), 'kept users are not touched'
  end

  def test_delete_after_disable_takes_targets_from_the_list
    disabled = purge(action: 'disable', execute: true).run
    result = purge(action: 'delete', execute: true, users_file: disabled.changed_list).run

    assert_equal %w[lg_plain lg_sub], result.summary[:deleted].sort
    assert_nil User.find('lg_plain').first
    assert_nil User.find('lg_sub').first
    assert_nil LinkedData::Models::Users::Subscription.find(@subscription_id).first
    assert_equal 0, count_pattern("GRAPH ?g { ?s ?p ?o . FILTER(?s = <#{@plain.id}>) }")
    refute_nil User.find('lg_project').first
  end

  def test_disabled_list_holds_only_the_users_changed
    result = purge(action: 'disable', execute: true, limit: 1).run

    assert_equal %w[lg_plain], result.summary[:disabled]
    assert_equal %w[username lg_plain], File.readlines(result.changed_list).map { |l| l.split("\t").first }
    assert_equal LEGACY, stored_hash('lg_sub'), 'beyond the limit, so untouched'
    [result.backup_path, result.changed_list, *result.lists.values].each do |path|
      assert_equal 0o600, File.stat(path).mode & 0o777, path
    end
  end

  def test_interrupted_run_still_lists_the_users_changed
    p = purge(action: 'disable', execute: true)
    calls = 0
    real_change = p.method(:change)
    p.define_singleton_method(:change) do |u, summary|
      raise Interrupt if (calls += 1) == 2

      real_change.call(u, summary)
    end

    assert_raises(Interrupt) { p.run }

    lists = Dir[File.join(@out, 'disabled-*.tsv')]
    assert_equal 1, lists.size
    assert_equal %w[username lg_plain], File.readlines(lists.first).map { |l| l.split("\t").first }
    assert_equal LEGACY, stored_hash('lg_sub'), 'interrupted before this one'
  end

  def test_backup_restores_a_deleted_user
    result = purge(action: 'delete', execute: true).run
    assert_nil User.find('lg_plain').first

    restore(result.backup_path)

    u = User.find('lg_plain').include(:email, :passwordHash).first
    refute_nil u
    assert_equal 'lg_plain@example.org', u.email
    assert_equal LEGACY, u.passwordHash
  end

  def test_users_list_still_skips_linked_users
    list = File.join(@out, 'list.tsv')
    File.write(list, "username\nlg_project\nlg_plain\nnobody\n")

    result = purge(users_file: list).run

    assert_equal %w[lg_plain], names(result.targets)
    assert_equal %w[lg_project], names(result.kept)
  end

  private

  def purge(**opts)
    LegacyPasswordUserPurge.new(out: @out, logger: Logger.new(File::NULL),
                                log_users: @log_users, log_keys: @log_keys, **opts)
  end

  def user(name, legacy: true, hash: nil, **attrs)
    u = User.new(username: name, email: "#{name}@example.org", password: 'a-password', **attrs)
    u.save
    if legacy || hash
      u.passwordHash = hash || LEGACY
      u.save
    end
    u
  end

  def stored_hash(name)
    User.find(name).include(:passwordHash).first.passwordHash
  end

  def names(rows)
    rows.map { |r| r.is_a?(Array) ? r.first.username : r.username }.sort
  end

  def log_file(name, column, rows)
    path = File.join(@out, name)
    File.write(path, "#{column}\trequests\tfirst_seen\tlast_seen\n" +
                     rows.map { |k, d| "#{k}\t3\t2016-01-01\t#{d}\n" }.join)
    path
  end

  def restore(path)
    File.readlines(path).group_by { |l| l.split(' ')[-2] }.each do |graph, lines|
      data = RDF::Graph.new
      RDF::NTriples::Reader.new(lines.map { |l| l.sub(/ <[^>]+> \.\n\z/, " .\n") }.join).each { |st| data << st }
      Goo.sparql_update_client.insert_data(data, graph: RDF::URI(graph[1..-2]))
    end
  end
end

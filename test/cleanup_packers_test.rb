require 'minitest/autorun'
require 'yaml'

load File.expand_path('../bin/utils/cleanup-packers', __dir__)

class CleanupPackersTest < Minitest::Test
  def setup
    @now = Time.utc(2026, 12, 14)
    @ec2 = Aws::EC2::Client.new(region: 'us-east-1', stub_responses: true)
    @ec2.stub_responses(:describe_subnets, subnets: [{subnet_id: 'subnet-build', vpc_id: 'vpc-build'}])
    @tags = { 'packer_owner' => 'runner-images-for-aws-ci', 'creator' => 'RunsOn', 'contact' => 'ops@runs-on.com' }
  end

  def builder(id, tags: @tags, **attributes)
    {instance_id: id, subnet_id: 'subnet-build', state: {name: 'running'}, launch_time: @now - 86_400,
     tags: tags.map { |key, value| {key: key, value: value} }}.merge(attributes)
  end

  def terminated
    @ec2.api_requests.select { |req| req[:operation_name] == :terminate_instances }.flat_map { |req| req[:params][:instance_ids] }
  end

  def test_only_old_ci_builders_in_managed_subnets_are_terminated_across_pages
    @ec2.stub_responses(:describe_instances, [
      {reservations: [{instances: [
        builder('i-old'), builder('i-active', launch_time: @now - 86_399),
        builder('i-unknown', launch_time: nil), builder('i-other', subnet_id: 'subnet-other'),
        builder('i-legacy', tags: @tags.except('packer_owner')),
        builder('i-local', tags: @tags.merge('packer_owner' => 'local')),
        builder('i-unrelated', tags: @tags.except('creator')),
        builder('i-wrong-contact', tags: @tags.merge('contact' => 'someone-else')),
        builder('i-terminated', state: {name: 'terminated'})
      ]}], next_token: 'page2'},
      {reservations: [{instances: [builder('i-stopped', state: {name: 'stopped'})]}]}
    ])

    capture_io { PackerCleanup.run(ec2: @ec2, now: @now, apply: true) }

    assert_equal %w[i-old i-stopped], terminated
    assert_equal [AmiNetwork::NETWORK_TAG], @ec2.api_requests.first[:params][:filters]
  end

  def test_default_is_preview_only
    @ec2.stub_responses(:describe_instances, reservations: [{instances: [builder('i-old')]}])
    assert_output(/Would terminate i-old/) { PackerCleanup.run(ec2: @ec2, now: @now) }
    assert_empty terminated
  end

  def test_requires_a_single_managed_vpc
    [[], [{vpc_id: 'vpc-a'}, {vpc_id: 'vpc-b'}]].each do |subnets|
      @ec2.stub_responses(:describe_subnets, subnets: subnets)
      assert_raises(RuntimeError) { PackerCleanup.run(ec2: @ec2, apply: true) }
      assert_empty terminated
    end
  end

  def test_only_the_ci_build_step_opts_in_and_expires_before_cleanup
    workflow = YAML.load_file(File.expand_path('../.github/workflows/build.yml', __dir__))
    step = workflow.dig('jobs', 'build', 'steps').find { |item| item['id'] == 'build' }
    assert_equal PackerCleanup::OWNER, step.dig('env', 'PKR_VAR_packer_owner')
    assert_operator step.fetch('timeout-minutes') * 60, :<, PackerCleanup::MIN_AGE

    templates = Dir.glob(File.expand_path('../patches/*/templates/*.pkr.hcl', __dir__))
    refute_empty templates
    templates.each do |file|
      hcl = File.read(file)
      assert_match(/variable "packer_owner" \{[^}]*default\s*= "local"/, hcl, file)
      assert_match(/run_tags = \{.*?packer_owner\s*= var.packer_owner/m, hcl, file)
      assert_equal 1, hcl.scan('var.packer_owner').size, file
    end
  end
end

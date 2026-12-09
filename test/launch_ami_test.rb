require 'minitest/autorun'

load File.expand_path('../bin/utils/launch-ami', __dir__)

class LaunchAmiTest < Minitest::Test
  def setup
    @ec2 = Aws::EC2::Client.new(region: 'us-east-1', stub_responses: true)
    @ec2.stub_responses(:describe_images, images: [{
      image_id: 'ami-test', name: 'test-image', architecture: 'x86_64',
      creation_date: '2026-12-08T10:00:00Z', block_device_mappings: []
    }])
    @ec2.stub_responses(:describe_subnets, subnets: [{subnet_id: 'subnet-test', vpc_id: 'vpc-test'}])
    @ec2.stub_responses(:describe_security_groups, security_groups: [])
    @ec2.stub_responses(:create_security_group, group_id: 'sg-new')
    @ec2.stub_responses(:run_instances, instances: [{instance_id: 'i-test'}])
    @ec2.stub_responses(:describe_instances, reservations: [{instances: [{instance_id: 'i-test', state: {name: 'running'}}]}])
  end

  # launch_ami ends by replacing the process with the SSM session.
  def exec(cmd)
    @exec_cmd = cmd
  end

  def sleep(_seconds); end

  def test_launch_creates_a_group_without_inbound_rules_in_the_subnet_vpc
    capture_io { launch_ami({ami_name_or_id: 'ami-test', shutdown: 15}, ec2: @ec2) }

    create = request_params(:create_security_group)
    assert_equal ['launch-ami', 'vpc-test'], create.values_at(:group_name, :vpc_id)
    assert_equal ['sg-new'], request_params(:run_instances)[:security_group_ids]
    refute request_params(:authorize_security_group_ingress)
    assert_includes @exec_cmd, 'aws ssm start-session --target i-test '
  end

  def test_launch_reuses_the_existing_group
    @ec2.stub_responses(:describe_security_groups, security_groups: [{group_id: 'sg-existing'}])

    capture_io { launch_ami({ami_name_or_id: 'ami-test', shutdown: 15}, ec2: @ec2) }

    assert_equal [{name: 'vpc-id', values: ['vpc-test']}, {name: 'group-name', values: ['launch-ami']}],
                 request_params(:describe_security_groups)[:filters]
    refute request_params(:create_security_group)
    assert_equal ['sg-existing'], request_params(:run_instances)[:security_group_ids]
  end

  def test_group_created_by_a_concurrent_launch_is_reused
    @ec2.stub_responses(:describe_security_groups, [{security_groups: []}, {security_groups: [{group_id: 'sg-other'}]}])
    @ec2.stub_responses(:create_security_group, 'InvalidGroup.Duplicate')

    assert_equal 'sg-other', launch_security_group(@ec2, 'vpc-test')
  end

  def test_ami_argument_may_follow_options
    options = parse_options(['--shutdown', '0', 'ubuntu24-full-x64'])

    assert_equal ['ubuntu24-full-x64', 0], options.values_at(:ami_name_or_id, :shutdown)
  end

  private

  def request_params(operation)
    @ec2.api_requests.find { |request| request[:operation_name] == operation }&.fetch(:params)
  end
end

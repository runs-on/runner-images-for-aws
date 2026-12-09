require 'minitest/autorun'

load File.expand_path('../bin/utils/launch-ami', __dir__)

class LaunchAmiTest < Minitest::Test
  def setup
    @ec2 = Aws::EC2::Client.new(region: 'us-east-1', stub_responses: true)
    @ec2.stub_responses(:describe_images, images: [{
      image_id: 'ami-test', name: 'test-image', architecture: 'x86_64',
      creation_date: '2026-12-08T10:00:00Z', block_device_mappings: []
    }])
    @ec2.stub_responses(:describe_subnets, subnets: [
      {subnet_id: 'subnet-b', vpc_id: 'vpc-test', availability_zone: 'us-east-1b', map_public_ip_on_launch: true},
      {subnet_id: 'subnet-a', vpc_id: 'vpc-test', availability_zone: 'us-east-1a', map_public_ip_on_launch: true}
    ])
    @ec2.stub_responses(:describe_route_tables, route_tables: [{routes: [
      {state: 'active', destination_cidr_block: '0.0.0.0/0', gateway_id: 'igw-test'}
    ]}])
    @ec2.stub_responses(:describe_instance_type_offerings, [
      {instance_type_offerings: []},
      {instance_type_offerings: [{instance_type: 'm8a.large', location: 'us-east-1b', location_type: 'availability-zone'}]}
    ])
    @ec2.stub_responses(:describe_security_groups, security_groups: [{group_id: 'sg-managed', ip_permissions: []}])
    @ec2.stub_responses(:run_instances, instances: [{instance_id: 'i-test'}])
    @ec2.stub_responses(:describe_instances, reservations: [{instances: [{instance_id: 'i-test', state: {name: 'running'}}]}])
  end

  # launch_ami ends by replacing the process with the SSM session.
  def exec(cmd)
    @exec_cmd = cmd
  end

  def sleep(_seconds); end

  def test_launch_uses_a_managed_subnet_that_offers_the_type_and_its_test_group
    capture_io { launch_ami({ami_name_or_id: 'ami-test', shutdown: 15}, ec2: @ec2) }

    managed_tag = {name: 'tag:runner-images-for-aws-network', values: ['managed']}
    assert_equal [{name: 'state', values: ['available']}, managed_tag], request_params(:describe_subnets)[:filters]
    assert_equal [{name: 'vpc-id', values: ['vpc-test']}, managed_tag], request_params(:describe_security_groups)[:filters]
    assert_equal ['subnet-b', ['sg-managed']], request_params(:run_instances).values_at(:subnet_id, :security_group_ids)
    refute request_params(:create_security_group)
    refute request_params(:authorize_security_group_ingress)
    assert_includes @exec_cmd, 'aws ssm start-session --target i-test '
  end

  def test_launch_refuses_a_managed_group_with_inbound_rules
    @ec2.stub_responses(:describe_security_groups, security_groups: [{group_id: 'sg-with-ingress', ip_permissions: [
      {ip_protocol: 'tcp', from_port: 22, to_port: 22, ip_ranges: [{cidr_ip: '192.0.2.1/32'}]}
    ]}])

    error = assert_raises(RuntimeError) { capture_io { launch_ami({ami_name_or_id: 'ami-test', shutdown: 15}, ec2: @ec2) } }

    assert_includes error.message, 'with no inbound rules'
    refute request_params(:run_instances)
  end

  def test_explicit_subnet_can_rely_on_a_public_ip_requested_at_launch
    @ec2.stub_responses(:describe_subnets, subnets: [
      {subnet_id: 'subnet-manual', vpc_id: 'vpc-manual', availability_zone: 'us-east-1b', map_public_ip_on_launch: false}
    ])
    @ec2.stub_responses(:describe_instance_type_offerings, instance_type_offerings: [
      {instance_type: 'm8a.large', location: 'us-east-1b', location_type: 'availability-zone'}
    ])

    assert_raises(RuntimeError) { AmiNetwork.subnet(@ec2, instance_type: 'm8a.large', subnet_id: 'subnet-manual') }
    subnet = AmiNetwork.subnet(
      @ec2, instance_type: 'm8a.large', subnet_id: 'subnet-manual', require_auto_assigned_ip: false
    )

    assert_equal 'subnet-manual', subnet.subnet_id
    assert_equal({subnet_ids: ['subnet-manual']}, request_params(:describe_subnets))
    refute request_params(:create_tags)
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

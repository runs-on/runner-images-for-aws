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
    @ec2.stub_responses(:create_security_group, group_id: 'sg-temp')
    @ec2.stub_responses(:run_instances, instances: [{instance_id: 'i-test'}])
    running = {reservations: [{instances: [{instance_id: 'i-test', state: {name: 'running'}}]}]}
    terminated = {reservations: [{instances: [{instance_id: 'i-test', state: {name: 'terminated'}}]}]}
    @ec2.stub_responses(:describe_instances, [running, running, terminated])
    @ec2.stub_responses(:delete_security_group, {})
    @options = {ami_name_or_id: 'ami-test', shutdown: 15}
  end

  def test_launch_uses_a_group_in_the_subnet_vpc_without_inbound_rules
    session = ->(id, windows) {
      assert_equal ['i-test', false], [id, windows]
      0
    }

    capture_io { assert_equal 0, launch_ami(@options, ec2: @ec2, session_launcher: session) }

    operations = @ec2.api_requests.map { |request| request[:operation_name] }
    assert_equal 'vpc-test', request_params(:create_security_group)[:vpc_id]
    assert_equal ['sg-temp'], request_params(:run_instances)[:security_group_ids]
    assert_equal 'sg-temp', request_params(:delete_security_group)[:group_id]
    assert_equal :describe_instances, operations[-2]
    assert_equal :delete_security_group, operations.last
    refute_includes operations, :authorize_security_group_ingress
    refute_includes operations, :describe_security_groups
    refute_includes operations, :terminate_instances
  end

  def test_failed_launch_cleans_up_the_unattached_group
    @ec2.stub_responses(:run_instances, 'InsufficientInstanceCapacity')

    capture_io do
      assert_raises(Aws::EC2::Errors::InsufficientInstanceCapacity) do
        launch_ami(@options, ec2: @ec2, session_launcher: ->(*) { flunk 'No session expected' })
      end
    end

    assert_equal 'sg-temp', request_params(:delete_security_group)[:group_id]
    assert_nil request_params(:terminate_instances)
  end

  def test_failed_session_terminates_the_timed_instance_then_cleans_up
    capture_io do
      assert_equal 17, launch_ami(@options, ec2: @ec2, session_launcher: ->(*) { 17 })
    end

    assert_equal ['i-test'], request_params(:terminate_instances)[:instance_ids]
    assert_equal :delete_security_group, @ec2.api_requests.last[:operation_name]
  end

  def test_shutdown_zero_preserves_the_running_instance_and_its_group
    stdout, = capture_io do
      assert_equal 0, launch_ami(@options.merge(shutdown: 0), ec2: @ec2, session_launcher: ->(*) { 0 })
    end

    assert_nil request_params(:terminate_instances)
    assert_nil request_params(:delete_security_group)
    assert_includes stdout, 'Delete sg-temp after terminating i-test.'
  end

  def test_shutdown_zero_preserves_the_instance_when_session_start_is_interrupted
    stdout, = capture_io do
      assert_raises(Interrupt) do
        launch_ami(@options.merge(shutdown: 0), ec2: @ec2, session_launcher: ->(*) { raise Interrupt })
      end
    end

    assert_nil request_params(:terminate_instances)
    assert_nil request_params(:delete_security_group)
    assert_includes stdout, 'Delete sg-temp after terminating i-test.'
  end

  private

  def request_params(operation)
    @ec2.api_requests.find { |request| request[:operation_name] == operation }&.fetch(:params)
  end
end

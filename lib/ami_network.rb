module AmiNetwork
  NETWORK_TAG = { name: 'tag:runner-images-for-aws-network', values: ['managed'] }.freeze

  module_function

  def subnet(ec2_client, instance_type:, subnet_id: nil, require_auto_assigned_ip: true)
    subnets = if subnet_id
                ec2_client.describe_subnets(subnet_ids: [subnet_id]).subnets
              else
                ec2_client.describe_subnets(
                  filters: [{ name: 'state', values: ['available'] }, NETWORK_TAG]
                ).subnets
              end

    if subnets.empty?
      raise 'No AMI subnet found. Deploy the build network or supply --subnet-id.'
    end
    if !subnet_id && subnets.map(&:vpc_id).uniq.length > 1
      raise 'Managed AMI subnets span multiple VPCs. Check the network tags in this region.'
    end

    candidates = subnets.sort_by { |candidate| [candidate.availability_zone, candidate.subnet_id] }
    rejections = []
    candidates.each do |candidate|
      reasons = subnet_rejection_reasons(
        ec2_client: ec2_client, subnet: candidate, instance_type: instance_type,
        require_auto_assigned_ip: require_auto_assigned_ip
      )
      return candidate if reasons.empty?

      rejections << "#{subnet_summary(candidate)}: #{reasons.join('; ')}"
    end
    raise "No AMI subnet can launch #{instance_type}:\n#{rejections.join("\n")}"
  end

  def test_security_group(ec2_client, vpc_id)
    groups = ec2_client.describe_security_groups(
      filters: [{ name: 'vpc-id', values: [vpc_id] }, NETWORK_TAG]
    ).security_groups
    unless groups.length == 1 && groups.first.ip_permissions.empty?
      raise "Expected one managed AMI test security group with no inbound rules in #{vpc_id}."
    end

    groups.first.group_id
  end

  def subnet_route_tables(ec2_client:, subnet:)
    route_tables = ec2_client.describe_route_tables(
      filters: [{ name: "association.subnet-id", values: [subnet.subnet_id] }]
    ).route_tables
    return route_tables unless route_tables.empty?

    ec2_client.describe_route_tables(
      filters: [
        { name: "vpc-id", values: [subnet.vpc_id] },
        { name: "association.main", values: ["true"] }
      ]
    ).route_tables
  end

  def subnet_has_public_ipv4_route?(ec2_client:, subnet:)
    subnet_route_tables(ec2_client: ec2_client, subnet: subnet).any? do |route_table|
      route_table.routes.any? do |route|
        route.state == "active" &&
          route.destination_cidr_block == "0.0.0.0/0" &&
          route.gateway_id&.start_with?("igw-")
      end
    end
  end

  def instance_type_offered_in_subnet?(ec2_client:, instance_type:, subnet:)
    ec2_client.describe_instance_type_offerings(
      location_type: "availability-zone",
      filters: [
        { name: "location", values: [subnet.availability_zone] },
        { name: "instance-type", values: [instance_type] }
      ]
    ).instance_type_offerings.any?
  end

  def subnet_rejection_reasons(ec2_client:, subnet:, instance_type:, require_auto_assigned_ip:)
    reasons = []

    if require_auto_assigned_ip && !subnet.map_public_ip_on_launch
      reasons << "does not auto-assign public IPv4 addresses"
    end
    unless subnet_has_public_ipv4_route?(ec2_client: ec2_client, subnet: subnet)
      reasons << "has no active 0.0.0.0/0 route to an internet gateway"
    end
    unless instance_type_offered_in_subnet?(ec2_client: ec2_client, instance_type: instance_type, subnet: subnet)
      reasons << "#{instance_type} is not offered in #{subnet.availability_zone}"
    end

    reasons
  end

  def subnet_summary(subnet)
    "#{subnet.subnet_id} (#{subnet.availability_zone}, vpc #{subnet.vpc_id})"
  end
end

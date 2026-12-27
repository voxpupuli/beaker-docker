# frozen_string_literal: true

require 'spec_helper'
require 'fakefs/spec_helpers'

module Beaker
  platforms = [
    'ubuntu-14.04-x86_64',
    'fedora-22-x86_64',
    'centos-7-x86_64',
    'el-10-x86_64',
    'sles-12-x86_64',
    'archlinux-2017.12.27-x86_64',
    'amazon-2023-x86_64',
  ]

  describe Docker do
    require 'docker'

    let(:hosts) do
      the_hosts = make_hosts
      the_hosts[2]['dockeropts'] = {
        Labels: {
          'one' => 3,
          'two' => 4,
        },
      }
      the_hosts
    end

    let(:logger) do
      logger = instance_double(Logger)
      allow(logger).to receive(:debug)
      allow(logger).to receive(:info)
      allow(logger).to receive(:warn)
      allow(logger).to receive(:error)
      allow(logger).to receive(:notify)
      logger
    end

    let(:options) do
      {
        logger: logger,
        forward_ssh_agent: true,
        provision: true,
        dockeropts: {
          Labels: {
            'one' => 1,
            'two' => 2,
          },
        },
      }
    end

    let(:image) do
      image = instance_double(::Docker::Image)
      allow(image).to receive(:id).and_return('zyxwvu')
      allow(image).to receive(:tag)
      image
    end

    let(:container_mode) do
      'rootless'
    end

    let(:container_config) do
      conf = {
        'HostConfig' => {
          'NetworkMode' => 'slirp4netns',
        },
        'NetworkSettings' => {
          'IPAddress' => '192.0.2.1',
          'Ports' => {
            '22/tcp' => [
              {
                'HostIp' => '0.0.0.0',
                'HostPort' => 8022,
              },
            ],
          },
          'Gateway' => '192.0.2.254',
        },
      }

      conf['HostConfig']['NetworkMode'] = 'bridge' unless container_mode == 'rootless'

      conf
    end

    let(:container) do
      container = instance_double(::Docker::Container)
      allow(container).to receive(:id).and_return('abcdef')
      allow(container).to receive(:start)
      allow(container).to receive(:stats)
      allow(container).to receive(:info).and_return(
        *(0..2).map { |index| { 'Names' => ["/spec-container-#{index}"] } },
      )
      allow(container).to receive(:json).and_return(container_config)
      allow(container).to receive(:kill)
      allow(container).to receive(:delete)
      allow(container).to receive(:exec)
      container
    end

    let(:docker) { ::Beaker::Docker.new(hosts, options) }

    let(:docker_options) { nil }

    let(:version) { { 'ApiVersion' => '1.18', 'Arch' => 'amd64', 'GitCommit' => '4749651', 'GoVersion' => 'go1.4.2', 'KernelVersion' => '3.16.0-37-generic', 'Os' => 'linux', 'Version' => '1.6.0' } }

    # These variables change how beaker-docker reaches a container or builds an
    # image. Clear them so the result doesn't depend on the machine running the
    # specs (WSLENV is set under WSL), and restore them afterwards so an example
    # can't leak a value into the next one. Assigning nil removes a variable, so
    # one that was unset beforehand is unset again.
    around do |example|
      names = %w[DOCKER_HOST DOCKER_IN_DOCKER DOCKER_BUILDARGS WSLENV]
      saved = names.to_h { |name| [name, ENV.fetch(name, nil)] }
      names.each { |name| ENV.delete(name) }
      example.run
    ensure
      saved.each { |name, value| ENV[name] = value }
    end

    before do
      allow(::Docker).to receive(:rootless?).and_return(true)
    end

    context 'with connection failure' do
      describe '#initialize' do
        before do
          require 'excon'
          allow(::Docker).to receive(:version).and_raise(Excon::Errors::SocketError.new(StandardError.new('oops'))).exactly(4).times
        end

        it 'fails when docker not present' do
          expect { docker }.to raise_error(RuntimeError, /Docker instance not connectable/)
          expect { docker }.to raise_error(RuntimeError, /Check your DOCKER_HOST variable has been set/)
          expect { docker }.to raise_error(RuntimeError, /If you are on OSX or Windows, you might not have Docker Machine setup correctly/)
          expect { docker }.to raise_error(RuntimeError, /Error was: oops/)
        end
      end
    end

    context 'with a working connection' do
      before do
        # Stub out all of the docker-api gem. we should never really call it from these tests
        allow(::Docker).to receive(:options).and_return(docker_options)
        allow(::Docker).to receive(:podman?).and_return(false)
        allow(::Docker).to receive(:version).and_return(version)
        allow(::Docker::Image).to receive(:build).and_return(image)
        allow(::Docker::Image).to receive(:create).and_return(image)
        allow(::Docker::Container).to receive(:create).and_return(container)
      end

      describe '#initialize' do
        it 'sets Docker options' do
          expect(::Docker).to receive(:options=).with({ write_timeout: 300, read_timeout: 300 }).once

          docker
        end

        context 'when Docker options are already set' do
          let(:docker_options) { { write_timeout: 600, foo: :bar } }

          it 'does not override Docker options' do
            expect(::Docker).to receive(:options=).with({ write_timeout: 600, read_timeout: 300, foo: :bar }).once

            docker
          end
        end

        it 'checks the Docker gem can work with the api' do
          expect { docker }.not_to raise_error
        end

        it 'hooks the Beaker logger into the Docker one' do
          expect(::Docker).to receive(:logger=).with(logger)

          docker
        end
      end

      describe '#nested_docker?' do
        let(:wslenv) { 'WT_SESSION:WT_PROFILE_ID' }
        let(:ssh_bound_host) { { 'docker_port_bindings' => { '22/tcp' => [{ 'HostPort' => '2222' }] } } }

        context 'when DOCKER_IN_DOCKER is set to a value' do
          %w[1 true TRUE yes on enabled].each do |value|
            it "is true for #{value.inspect}" do
              ENV['DOCKER_IN_DOCKER'] = value

              expect(docker.nested_docker?).to be true
            end
          end

          ['false', 'FALSE', ' False ', '0', 'no', 'off', 'Off'].each do |value|
            it "is false for #{value.inspect}" do
              ENV['DOCKER_IN_DOCKER'] = value

              expect(docker.nested_docker?).to be false
            end
          end

          it 'is false under WSL when it is false' do
            ENV['DOCKER_IN_DOCKER'] = 'false'
            ENV['WSLENV'] = wslenv

            expect(docker.nested_docker?).to be false
          end

          it 'is true under WSL when the ssh port is bound explicitly and it is true' do
            ENV['DOCKER_IN_DOCKER'] = 'true'
            ENV['WSLENV'] = wslenv

            expect(docker.nested_docker?(ssh_bound_host)).to be true
          end
        end

        [nil, '', '  '].each do |value|
          context "when DOCKER_IN_DOCKER is #{value.inspect}" do
            before do
              ENV['DOCKER_IN_DOCKER'] = value
            end

            it 'is false outside WSL' do
              expect(docker.nested_docker?).to be false
            end

            it 'is true under WSL' do
              ENV['WSLENV'] = wslenv

              expect(docker.nested_docker?).to be true
            end

            it 'is false under WSL when the ssh port is bound explicitly' do
              ENV['WSLENV'] = wslenv

              expect(docker.nested_docker?(ssh_bound_host)).to be false
            end
          end
        end
      end

      describe '#install_ssh_components' do
        let(:test_container) { object_double(container) }
        let(:host) { hosts[0] }

        platforms.each do |platform|
          it 'calls exec at least twice' do
            host['platform'] = platform
            expect(test_container).to receive(:exec).at_least(:twice)
            docker.install_ssh_components(test_container, host)
          end
        end

        # container.exec runs an argv without a shell, so every element has to be
        # a complete argument: no literal quotes and nothing split on spaces.
        describe 'exec argument vectors' do
          # a plain method rather than a let: the group is already at the
          # RSpec/MultipleMemoizedHelpers limit
          def recorded_commands(container)
            commands = []
            allow(container).to receive(:exec) { |cmd| commands << cmd }
            commands
          end

          platforms.each do |platform|
            it "does not pass literal quotes as part of an argument on #{platform}" do
              commands = recorded_commands(test_container)
              host['platform'] = platform
              docker.install_ssh_components(test_container, host)

              expect(commands.flatten).not_to include(a_string_matching(/\A'|'\z/))
            end
          end

          it 'runs the pam_loginuid fix through a shell so that the glob is expanded' do
            commands = recorded_commands(test_container)
            host['platform'] = 'ubuntu-20.04-x86_64'
            docker.install_ssh_components(test_container, host)

            pam = commands.find { |cmd| cmd.join(' ').include?('pam_loginuid') }
            expect(pam.first(2)).to eq(['/bin/sh', '-c'])
            expect(pam.length).to eq(3)
            expect(pam.last).to start_with("sed '").and end_with("' -i /etc/pam.d/*")
          end

          %w[sles-12-x86_64 archlinux-2017.12.27-x86_64].each do |platform|
            it "passes the UsePAM sed expression as a single argument on #{platform}" do
              commands = recorded_commands(test_container)
              host['platform'] = platform
              docker.install_ssh_components(test_container, host)

              expect(commands).to include(['sed', '-ri', 's/^#?UsePAM .*/UsePAM no/', '/etc/ssh/sshd_config'])
            end
          end

          it 'copies the vendor sshd_config before editing it on sles' do
            commands = recorded_commands(test_container)
            host['platform'] = 'sles-16-x86_64'
            docker.install_ssh_components(test_container, host)

            fix = ['/bin/sh', '-c', 'if [ ! -e /etc/ssh/sshd_config ]; then cp /usr/etc/ssh/sshd_config /etc/ssh/sshd_config; fi']
            sed = ['sed', '-ri', 's/^#?UsePAM .*/UsePAM no/', '/etc/ssh/sshd_config']
            expect(commands.index(fix)).to be < commands.index(sed)
          end
        end

        {
          'el-7' => 'yum',
          'centos-7' => 'yum',
          'el-8' => 'dnf',
          'el-10' => 'dnf',
          'el-11' => 'dnf',
          'fedora-21' => 'yum',
          'fedora-22' => 'dnf',
          'fedora-39' => 'dnf',
          'fedora-40' => 'dnf',
          'fedora-45' => 'dnf',
          'amazon-2023' => 'dnf',
        }.each do |os, manager|
          it "selects #{manager} for both sshd install paths on #{os}" do
            host['platform'] = Beaker::Platform.new("#{os}-x86_64")
            host['image'] = 'foobar'
            allow(test_container).to receive(:exec)
            expect(test_container).to receive(:exec).with([manager, 'install', '-y', 'sudo', 'openssh-server', 'openssh-clients'])
            docker.install_ssh_components(test_container, host)

            expect(docker.send(:dockerfile_for, host)).to include("RUN #{manager} clean all")
          end
        end

        it 'accepts alpine as valid platform' do
          host['platform'] = Beaker::Platform.new('alpine-3.8-x86_64')
          expect(test_container).to receive(:exec).at_least(:twice)
          docker.install_ssh_components(test_container, host)
        end

        it 'raises an error with an unsupported platform' do
          host['platform'] = Beaker::Platform.new('windows-11-64')
          expect { docker.install_ssh_components(test_container, host) }.to raise_error(RuntimeError, /windows/)
        end
      end

      describe '#provision' do
        before do
          allow(docker).to receive(:dockerfile_for)
        end

        context 'when the host has "tag" defined' do
          before do
            hosts.each do |host|
              host['tag'] = 'my_tag'
            end
          end

          it 'tags the image with the value of the tag' do
            expect(image).to receive(:tag).with({ repo: 'my_tag' }).exactly(3).times
            docker.provision
          end
        end

        context 'when the host has "use_image_entry_point" set to true on the host' do
          before do
            hosts.each do |host|
              host['use_image_entry_point'] = true
            end
          end

          it 'does not call #dockerfile_for but run methods necessary for ssh installation' do
            expect(docker).not_to receive(:dockerfile_for)
            expect(docker).to receive(:install_ssh_components).exactly(3).times # once per host
            expect(docker).to receive(:fix_ssh).exactly(3).times # once per host
            docker.provision
          end
        end

        context 'when the host has a "dockerfile" for the host' do
          before do
            allow(docker).to receive(:buildargs_for).and_return('buildargs')
            hosts.each do |host|
              host['dockerfile'] = 'mydockerfile'
            end
          end

          it 'does not call #dockerfile_for but run methods necessary for ssh installation' do
            allow(File).to receive(:exist?).with('mydockerfile').and_return(true)
            allow(::Docker::Image).to receive(:build_from_dir).with('/', hash_including(rm: true, buildargs: 'buildargs')).and_return(image)
            expect(docker).not_to receive(:dockerfile_for)
            expect(docker).to receive(:install_ssh_components).exactly(3).times # once per host
            expect(docker).to receive(:fix_ssh).exactly(3).times # once per host
            docker.provision
          end
        end

        it 'calls image create for hosts when use_image_as_is is defined' do
          hosts.each do |host|
            host['use_image_as_is'] = true
            expect(docker).not_to receive(:install_ssh_components)
            expect(docker).not_to receive(:fix_ssh)
            expect(::Docker::Image).to receive(:create).with('fromImage' => host['image']) # once per host
            expect(::Docker::Image).not_to receive(:build)
            expect(::Docker::Image).not_to receive(:build_from_dir)
          end

          docker.provision
        end

        it 'calls dockerfile_for with all the hosts' do
          hosts.each do |host|
            allow(docker).to receive(:dockerfile_for).with(host).and_return('')
            expect(docker).not_to receive(:install_ssh_components)
            expect(docker).not_to receive(:fix_ssh)
            expect(docker).to receive(:dockerfile_for).with(host)
          end

          docker.provision
        end

        it 'passes the Dockerfile on to Docker::Image.create' do
          allow(docker).to receive(:dockerfile_for).and_return('special testing value')
          expect(::Docker::Image).to receive(:build).with('special testing value', { rm: true, buildargs: '{}' })

          docker.provision
        end

        it 'passes the buildargs from ENV DOCKER_BUILDARGS on to Docker::Image.create' do
          allow(docker).to receive(:dockerfile_for).and_return('special testing value')
          ENV['DOCKER_BUILDARGS'] = 'HTTP_PROXY=http://1.1.1.1:3128'
          expect(::Docker::Image).to receive(:build).with('special testing value', { rm: true, buildargs: '{"HTTP_PROXY":"http://1.1.1.1:3128"}' })

          docker.provision
        end

        it 'passes the multiple buildargs from ENV DOCKER_BUILDARGS on to Docker::Image.create' do
          allow(docker).to receive(:dockerfile_for).and_return('special testing value')
          ENV['DOCKER_BUILDARGS'] = 'HTTP_PROXY=http://1.1.1.1:3128	HTTPS_PROXY=https://1.1.1.1:3129'
          expect(::Docker::Image).to receive(:build).with('special testing value', { rm: true, buildargs: '{"HTTP_PROXY":"http://1.1.1.1:3128","HTTPS_PROXY":"https://1.1.1.1:3129"}' })

          docker.provision
        end

        it 'keeps equal signs in the values of ENV DOCKER_BUILDARGS' do
          allow(docker).to receive(:dockerfile_for).and_return('special testing value')
          ENV['DOCKER_BUILDARGS'] = 'HTTP_PROXY=http://1.1.1.1:3128/?a=b&c=d TOKEN=YWJjZA== EMPTY= UNSET'
          expected = '{"HTTP_PROXY":"http://1.1.1.1:3128/?a=b&c=d","TOKEN":"YWJjZA==","EMPTY":"","UNSET":null}'
          expect(::Docker::Image).to receive(:build).with('special testing value', { rm: true, buildargs: expected })

          docker.provision
        ensure
          ENV.delete('DOCKER_BUILDARGS')
        end

        it 'creates a container with correct image and hostname' do
          hosts.each_with_index do |host, _index|
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Image]).to eq(image.id)
              expect(args[:Hostname]).to eq(host.name)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a container with correct host config settings' do
          hosts.each_with_index do |_host, _index|
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PublishAllPorts]).to be true
              expect(args[:HostConfig][:Privileged]).to be true
              expect(args[:HostConfig][:RestartPolicy][:Name]).to eq('always')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a container with correct port bindings' do
          hosts.each_with_index do |_host, _index|
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostPort']).to be_a(String)
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostIp']).to eq('0.0.0.0')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a container with correct labels and name' do
          hosts.each_with_index do |_host, index|
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Labels][:one]).to eq(((index == 2) ? 3 : 1))
              expect(args[:Labels][:two]).to eq(((index == 2) ? 4 : 2))
              expect(args[:name]).to match(/\Abeaker-/)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a named container with correct basic properties' do
          hosts.each_with_index do |host, index|
            container_name = "spec-container-#{index}"
            host['docker_container_name'] = container_name

            allow(::Docker::Container).to receive(:all).and_return([])
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Image]).to eq(image.id)
              expect(args[:Hostname]).to eq(host.name)
              expect(args[:name]).to eq(container_name)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a named container with correct host config' do
          hosts.each_with_index do |host, index|
            container_name = "spec-container-#{index}"
            host['docker_container_name'] = container_name

            allow(::Docker::Container).to receive(:all).and_return([])
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PublishAllPorts]).to be true
              expect(args[:HostConfig][:Privileged]).to be true
              expect(args[:HostConfig][:RestartPolicy][:Name]).to eq('always')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a named container with correct port bindings and labels' do
          hosts.each_with_index do |host, index|
            container_name = "spec-container-#{index}"
            host['docker_container_name'] = container_name

            allow(::Docker::Container).to receive(:all).and_return([])
            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostPort']).to be_a(String)
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostIp']).to eq('0.0.0.0')
              expect(args[:Labels][:one]).to eq(((index == 2) ? 3 : 1))
              expect(args[:Labels][:two]).to eq(((index == 2) ? 4 : 2))
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a container with volumes bound' do
          hosts.each_with_index do |host, _index|
            host['mount_folders'] = {
              'mount1' => {
                'host_path' => '/source_folder',
                'container_path' => '/mount_point',
              },
              'mount2' => {
                'host_path' => '/another_folder',
                'container_path' => '/another_mount',
                'opts' => 'ro',
              },
              'mount3' => {
                'host_path' => '/different_folder',
                'container_path' => '/different_mount',
                'opts' => 'rw',
              },
              'mount4' => {
                'host_path' => './',
                'container_path' => '/relative_mount',
              },
              'mount5' => {
                'host_path' => 'local_folder',
                'container_path' => '/another_relative_mount',
              },
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:Binds]).to eq([
                                                        '/source_folder:/mount_point:z',
                                                        '/another_folder:/another_mount:ro',
                                                        '/different_folder:/different_mount:rw',
                                                        "#{File.expand_path('./')}:/relative_mount:z",
                                                        "#{File.expand_path('local_folder')}:/another_relative_mount:z",
                                                      ])
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a volume container with correct image and hostname' do
          hosts.each_with_index do |host, _index|
            host['mount_folders'] = {
              'mount1' => {
                'host_path' => '/source_folder',
                'container_path' => '/mount_point',
              },
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Image]).to eq(image.id)
              expect(args[:Hostname]).to eq(host.name)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a volume container with correct labels and name' do
          hosts.each_with_index do |host, index|
            host['mount_folders'] = {
              'mount1' => {
                'host_path' => '/source_folder',
                'container_path' => '/mount_point',
              },
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Labels][:one]).to eq(((index == 2) ? 3 : 1))
              expect(args[:Labels][:two]).to eq(((index == 2) ? 4 : 2))
              expect(args[:name]).to match(/\Abeaker-/)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a volume container with correct port bindings' do
          hosts.each_with_index do |host, _index|
            host['mount_folders'] = {
              'mount1' => {
                'host_path' => '/source_folder',
                'container_path' => '/mount_point',
              },
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostPort']).to be_a(String)
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostIp']).to eq('0.0.0.0')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a volume container with correct container settings' do
          hosts.each_with_index do |host, _index|
            host['mount_folders'] = {
              'mount1' => {
                'host_path' => '/source_folder',
                'container_path' => '/mount_point',
              },
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PublishAllPorts]).to be true
              expect(args[:HostConfig][:Privileged]).to be true
              expect(args[:HostConfig][:RestartPolicy][:Name]).to eq('always')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a container with capabilities added' do
          hosts.each_with_index do |host, _index|
            host['docker_cap_add'] = %w[NET_ADMIN SYS_ADMIN]

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:CapAdd]).to eq(%w[NET_ADMIN SYS_ADMIN])
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a cap container with correct image and hostname' do
          hosts.each_with_index do |host, _index|
            host['docker_cap_add'] = %w[NET_ADMIN SYS_ADMIN]

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Image]).to eq(image.id)
              expect(args[:Hostname]).to eq(host.name)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a cap container with correct labels and name' do
          hosts.each_with_index do |host, index|
            host['docker_cap_add'] = %w[NET_ADMIN SYS_ADMIN]

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Labels][:one]).to eq(((index == 2) ? 3 : 1))
              expect(args[:Labels][:two]).to eq(((index == 2) ? 4 : 2))
              expect(args[:name]).to match(/\Abeaker-/)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a cap container with correct host config' do
          hosts.each_with_index do |host, _index|
            host['docker_cap_add'] = %w[NET_ADMIN SYS_ADMIN]

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostPort']).to be_a(String)
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostIp']).to eq('0.0.0.0')
              expect(args[:HostConfig][:PublishAllPorts]).to be true
              expect(args[:HostConfig][:RestartPolicy][:Name]).to eq('always')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a container with port bindings' do
          hosts.each_with_index do |host, _index|
            host['docker_port_bindings'] = {
              '8080/tcp' => [{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }],
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:ExposedPorts]).to eq({ '8080/tcp' => {} })
              expect(args[:HostConfig][:PortBindings]['8080/tcp']).to eq([{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }])
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a port binding container with correct image and hostname' do
          hosts.each_with_index do |host, _index|
            host['docker_port_bindings'] = {
              '8080/tcp' => [{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }],
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Image]).to eq(image.id)
              expect(args[:Hostname]).to eq(host.name)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a port binding container with correct labels and name' do
          hosts.each_with_index do |host, index|
            host['docker_port_bindings'] = {
              '8080/tcp' => [{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }],
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:Labels][:one]).to eq(((index == 2) ? 3 : 1))
              expect(args[:Labels][:two]).to eq(((index == 2) ? 4 : 2))
              expect(args[:name]).to match(/\Abeaker-/)
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a port binding container with correct port bindings' do
          hosts.each_with_index do |host, _index|
            host['docker_port_bindings'] = {
              '8080/tcp' => [{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }],
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostPort']).to be_a(String)
              expect(args[:HostConfig][:PortBindings]['22/tcp'][0]['HostIp']).to eq('0.0.0.0')
            end.and_return(container)
          end

          docker.provision
        end

        it 'creates a port binding container with correct container settings' do
          hosts.each_with_index do |host, _index|
            host['docker_port_bindings'] = {
              '8080/tcp' => [{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }],
            }

            expect(::Docker::Container).to receive(:create) do |args|
              expect(args[:HostConfig][:PublishAllPorts]).to be true
              expect(args[:HostConfig][:Privileged]).to be true
              expect(args[:HostConfig][:RestartPolicy][:Name]).to eq('always')
            end.and_return(container)
          end

          docker.provision
        end

        it 'starts the container' do
          expect(container).to receive(:start)

          docker.provision
        end

        context 'when connecting to ssh' do
          %w[rootless privileged].each do |mode|
            context "when #{mode}" do
              let(:container_mode) do
                mode
              end

              it 'exposes port 22 to beaker' do
                docker.provision

                expect(hosts[0]['ip']).to eq '127.0.0.1'
                expect(hosts[0]['port']).to eq 8022
              end

              it 'exposes port 22 to beaker when using DOCKER_HOST' do
                ENV['DOCKER_HOST'] = 'tcp://192.0.2.2:2375'
                docker.provision

                expect(hosts[0]['ip']).to eq '192.0.2.2'
                expect(hosts[0]['port']).to eq 8022
              end

              it 'has ssh agent forwarding enabled' do
                docker.provision

                expect(hosts[0]['ip']).to eq '127.0.0.1'
                expect(hosts[0]['port']).to eq 8022
                expect(hosts[0]['ssh'][:password]).to eq 'root'
                expect(hosts[0]['ssh'][:port]).to eq 8022
                expect(hosts[0]['ssh'][:forward_agent]).to be true
              end

              it 'connects to gateway ip' do
                FakeFS do
                  FileUtils.touch('/.dockerenv')
                  docker.provision

                  expect(hosts[0]['ip']).to eq '192.0.2.254'
                  expect(hosts[0]['port']).to eq 8022
                end
              end

              it 'connects to gateway ip inside a podman container' do
                FakeFS do
                  FileUtils.mkdir_p('/run')
                  FileUtils.touch('/run/.containerenv')
                  docker.provision

                  expect(hosts[0]['ip']).to eq '192.0.2.254'
                  expect(hosts[0]['port']).to eq 8022
                end
              end
            end
          end

          context 'when using newer docker-ce where IPs are only in Networks' do
            let(:container_config) do
              {
                'HostConfig' => {
                  'NetworkMode' => 'bridge',
                },
                'NetworkSettings' => {
                  'Ports' => {
                    '22/tcp' => [
                      {
                        'HostIp' => '0.0.0.0',
                        'HostPort' => 8022,
                      },
                    ],
                  },
                  'Networks' => {
                    'bridge' => {
                      'Gateway' => '192.0.2.254',
                      'IPAddress' => '192.0.2.10',
                    },
                  },
                },
              }
            end

            it 'falls back to Networks[NetworkMode][IPAddress]' do
              ENV['DOCKER_IN_DOCKER'] = 'true'
              FakeFS do
                FileUtils.touch('/.dockerenv')
                docker.provision

                expect(hosts[0]['ip']).to eq '192.0.2.10'
                expect(hosts[0]['port']).to eq 22
                expect(hosts[0]['vm_ip']).to eq '192.0.2.10'
              end
            end

            it 'stills finds gateway' do
              ENV['DOCKER_IN_DOCKER'] = nil
              ENV['DOCKER_HOST'] = nil
              FakeFS do
                FileUtils.touch('/.dockerenv')
                docker.provision

                expect(hosts[0]['ip']).to eq '192.0.2.254'
                expect(hosts[0]['port']).to eq 8022
                expect(hosts[0]['vm_ip']).to eq '192.0.2.10'
              end
            end
          end

          context 'when running under WSL' do
            # Not the default 8022, so that a test can't pass by accident using the fixture's port.
            # Docker reports the published port as a string.
            let(:ssh_binding) { [{ 'HostPort' => '2222', 'HostIp' => '127.0.0.1' }] }

            # The container reports the published ssh port. The nested code path ignores it.
            let(:container_config) do
              {
                'HostConfig' => {
                  'NetworkMode' => 'slirp4netns',
                },
                'NetworkSettings' => {
                  'IPAddress' => '192.0.2.1',
                  'Ports' => {
                    '22/tcp' => ssh_binding,
                  },
                  'Gateway' => '192.0.2.254',
                },
              }
            end

            before do
              ENV['WSLENV'] = 'WT_SESSION:WT_PROFILE_ID'
              allow(docker).to receive(:in_container?).and_return(false)
            end

            it 'is treated like docker-in-docker and connects to the container IP' do
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.1'
              expect(hosts[0]['port']).to eq 22
            end

            it 'creates the container with the requested binding and connects through it when the ssh port is bound explicitly' do
              hosts[0]['docker_port_bindings'] = { '22/tcp' => ssh_binding }
              created = []
              allow(::Docker::Container).to receive(:create) do |args|
                created << args
                container
              end
              docker.provision

              expect(created.first[:HostConfig][:PortBindings]['22/tcp']).to eq(ssh_binding)
              expect(hosts[0]['ip']).to eq '127.0.0.1'
              expect(hosts[0]['port']).to eq '2222'
            end

            it 'uses the DOCKER_HOST address with the published port when the ssh port is bound explicitly' do
              ENV['DOCKER_HOST'] = 'tcp://192.0.2.2:2375'
              ssh_binding.first['HostIp'] = '0.0.0.0'
              hosts[0]['docker_port_bindings'] = { '22/tcp' => ssh_binding }
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.2'
              expect(hosts[0]['port']).to eq '2222'
            end

            it 'uses the bridge gateway with the published port inside a container when the ssh port is bound explicitly' do
              allow(docker).to receive(:in_container?).and_return(true)
              ssh_binding.first['HostIp'] = '0.0.0.0'
              hosts[0]['docker_port_bindings'] = { '22/tcp' => ssh_binding }
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.254'
              expect(hosts[0]['port']).to eq '2222'
            end

            it 'keeps direct routing for a loopback-only publication outside the daemon namespace' do
              allow(docker).to receive(:in_container?).and_return(true)
              hosts[0]['docker_port_bindings'] = { '22/tcp' => ssh_binding }
              container_config['NetworkSettings']['PortBindings'] = { '22/tcp' => ssh_binding }
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.1'
              expect(hosts[0]['port']).to eq 22
            end

            it 'uses a reachable binding when the first published address is loopback' do
              ENV['DOCKER_HOST'] = 'tcp://192.0.2.2:2375'
              ssh_binding << { 'HostPort' => '3333', 'HostIp' => '0.0.0.0' }
              hosts[0]['docker_port_bindings'] = { '22/tcp' => ssh_binding }
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.2'
              expect(hosts[0]['port']).to eq '3333'
            end

            it 'is still treated like docker-in-docker when only other ports are bound' do
              hosts[0]['docker_port_bindings'] = {
                '8080/tcp' => [{ 'HostPort' => '8080', 'HostIp' => '0.0.0.0' }],
              }
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.1'
              expect(hosts[0]['port']).to eq 22
            end

            [nil, []].each do |empty_binding|
              it "is still treated like docker-in-docker when the ssh binding is #{empty_binding.inspect}" do
                hosts[0]['docker_port_bindings'] = { '22/tcp' => empty_binding }
                docker.provision

                expect(hosts[0]['ip']).to eq '192.0.2.1'
                expect(hosts[0]['port']).to eq 22
              end
            end

            it 'keeps connecting to the container IP with DOCKER_IN_DOCKER even if the ssh port is bound explicitly' do
              ENV['DOCKER_IN_DOCKER'] = 'true'
              hosts[0]['docker_port_bindings'] = { '22/tcp' => ssh_binding }
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.1'
              expect(hosts[0]['port']).to eq 22
            end
          end

          context 'when using podman where Networks is keyed by network name instead of NetworkMode' do
            let(:container_config) do
              {
                'HostConfig' => {
                  'NetworkMode' => 'bridge',
                },
                'NetworkSettings' => {
                  'Ports' => {
                    '22/tcp' => [
                      {
                        'HostIp' => '0.0.0.0',
                        'HostPort' => 8022,
                      },
                    ],
                  },
                  'Networks' => {
                    'podman' => {
                      'Gateway' => '192.0.2.254',
                      'IPAddress' => '192.0.2.10',
                    },
                  },
                },
              }
            end

            it 'falls back to the first network for the container IP' do
              ENV['DOCKER_IN_DOCKER'] = 'true'
              docker.provision

              expect(hosts[0]['ip']).to eq '192.0.2.10'
              expect(hosts[0]['port']).to eq 22
              expect(hosts[0]['vm_ip']).to eq '192.0.2.10'
            end

            it 'still connects via the published port from the host' do
              ENV['DOCKER_IN_DOCKER'] = nil
              ENV['DOCKER_HOST'] = nil
              docker.provision

              expect(hosts[0]['ip']).to eq '127.0.0.1'
              expect(hosts[0]['port']).to eq 8022
              expect(hosts[0]['vm_ip']).to eq '192.0.2.10'
            end
          end
        end

        it 'generates a new /etc/hosts file referencing each host' do
          ENV['DOCKER_HOST'] = nil
          docker.provision
          hosts.each do |host|
            allow(docker).to receive(:get_domain_name).with(host).and_return('labs.lan')
            etc_hosts = <<~HOSTS
              127.0.0.1\tlocalhost localhost.localdomain
              192.0.2.1\tvm1.labs.lan vm1
              192.0.2.1\tvm2.labs.lan vm2
              192.0.2.1\tvm3.labs.lan vm3
            HOSTS
            expect(docker).to receive(:set_etc_hosts).with(host, etc_hosts).once
          end
          docker.hack_etc_hosts(hosts, options)
        end

        it 'records the image and container for later' do
          docker.provision

          expect(hosts[0]['docker_image_id']).to eq image.id
          expect(hosts[0]['docker_container_id']).to eq container.id
        end

        context 'when provision=false' do
          let(:options) do
            {
              logger: logger,
              forward_ssh_agent: true,
              provision: false,
            }
          end

          it 'fixes ssh' do
            hosts.each_with_index do |host, index|
              container_name = "spec-container-#{index}"
              host['docker_container_name'] = container_name

              allow(::Docker::Container).to receive(:all).and_return([container])
              expect(docker).to receive(:fix_ssh).once
            end
            docker.provision
          end

          it 'does not create a container if a named one already exists' do
            hosts.each_with_index do |host, index|
              container_name = "spec-container-#{index}"
              host['docker_container_name'] = container_name

              allow(::Docker::Container).to receive(:all).and_return([container])
              expect(::Docker::Container).not_to receive(:create)
            end

            docker.provision
          end
        end
      end

      describe '#cleanup' do
        before do
          # get into a state where there's something to clean
          allow(::Docker::Container).to receive(:all).and_return([container])
          allow(::Docker::Image).to receive(:remove).with(image.id)
          allow(docker).to receive(:dockerfile_for)
          docker.provision
        end

        it 'stops the containers' do
          allow(docker).to receive(:sleep).and_return(true)
          expect(container).to receive(:kill)
          docker.cleanup
        end

        it 'deletes the containers' do
          allow(docker).to receive(:sleep).and_return(true)
          expect(container).to receive(:delete)
          docker.cleanup
        end

        it 'deletes the images' do
          allow(docker).to receive(:sleep).and_return(true)
          expect(::Docker::Image).to receive(:remove).with(image.id)
          docker.cleanup
        end

        # docker-api converts Excon HTTP errors into Docker::Error::* exceptions
        context 'when docker-api raises Docker errors' do
          before do
            allow(docker).to receive(:sleep).and_return(true)
          end

          it 'continues with the next step when the container cannot be killed because it is not running' do
            allow(container).to receive(:kill).and_raise(::Docker::Error::ConflictError, 'container is not running')
            expect(container).to receive(:delete).exactly(3).times
            expect { docker.cleanup }.not_to raise_error
          end

          it 'still removes the images when deleting the container fails' do
            allow(container).to receive(:delete).and_raise(::Docker::Error::NotFoundError, 'no such container')
            expect(::Docker::Image).to receive(:remove).with(image.id).exactly(3).times
            expect { docker.cleanup }.not_to raise_error
          end

          it 'continues cleanup for other hosts after a container lookup fails' do
            allow(docker).to receive(:find_container).and_call_original
            allow(docker).to receive(:find_container)
              .with(hosts[0])
              .and_raise(::Docker::Error::TimeoutError, 'lookup timed out')
            expect(logger).to receive(:warn).with("lookup of container for #{hosts[0].name} failed: lookup timed out")
            expect(container).to receive(:delete).with(force: true).twice
            expect(::Docker::Image).to receive(:remove).with(image.id).twice

            docker.cleanup
          end

          it 'logs the error message' do
            allow(container).to receive(:kill).and_raise(::Docker::Error::ConflictError, 'container is not running')
            expect(logger).to receive(:warn).with(/stop of container abcdef failed: container is not running/).at_least(:once)
            docker.cleanup
          end
        end

        it 'does not delete the image if docker_preserve_image is set to true' do
          allow(docker).to receive(:sleep).and_return(true)
          hosts.each do |host|
            host['docker_preserve_image'] = true
          end
          expect(::Docker::Image).not_to receive(:remove)
          docker.cleanup
        end

        it 'deletes the image if docker_preserve_image is set to false' do
          allow(docker).to receive(:sleep).and_return(true)
          hosts.each do |host|
            host['docker_preserve_image'] = false
          end
          expect(::Docker::Image).to receive(:remove).with(image.id)
          docker.cleanup
        end
      end

      describe '#dockerfile_for' do
        FakeFS.deactivate!
        it 'raises on an unsupported platform' do
          expect { docker.send(:dockerfile_for, make_host('none', { 'platform' => 'solaris-11-64', 'image' => 'foobar' })) }.to raise_error(/platform solaris-11-64 not yet supported/)
        end

        it 'sets "ENV container docker"' do
          FakeFS.deactivate!
          platforms.each do |platform|
            dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                  'platform' => platform,
                                                                  'image' => 'foobar',
                                                                }))
            expect(dockerfile).to include('ENV container docker')
          end
        end

        it 'adds docker_image_first_commands as RUN statements' do
          FakeFS.deactivate!
          platforms.each do |platform|
            dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                  'platform' => platform,
                                                                  'image' => 'foobar',
                                                                  'docker_image_first_commands' => [
                                                                    'special one',
                                                                    'special two',
                                                                    'special three',
                                                                  ],
                                                                }))

            expect(dockerfile).to match(/RUN special one\nRUN special two\nRUN special three/)
          end
        end

        it 'adds docker_image_commands as RUN statements' do
          FakeFS.deactivate!
          platforms.each do |platform|
            dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                  'platform' => platform,
                                                                  'image' => 'foobar',
                                                                  'docker_image_commands' => [
                                                                    'special one',
                                                                    'special two',
                                                                    'special three',
                                                                  ],
                                                                }))

            expect(dockerfile).to match(/RUN special one\nRUN special two\nRUN special three/)
          end
        end

        it 'adds docker_image_entrypoint' do
          FakeFS.deactivate!
          platforms.each do |platform|
            dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                  'platform' => platform,
                                                                  'image' => 'foobar',
                                                                  'docker_image_entrypoint' => '/bin/bash',
                                                                }))

            expect(dockerfile).to include('ENTRYPOINT /bin/bash')
          end
        end

        # RUN is executed by /bin/sh, which is dash on Debian/Ubuntu (or ash
        # on busybox), so bash builtins such as compgen are not available.
        it 'configures sshd using POSIX sh only' do
          FakeFS.deactivate!
          platforms.each do |platform|
            dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                  'platform' => platform,
                                                                  'image' => 'foobar',
                                                                }))

            expect(dockerfile).not_to include('compgen')
            expect(dockerfile).to include('RUN set -- /etc/ssh/sshd_config; for f in /etc/ssh/sshd_config.d/*; do if [ -f "$f" ]; then set -- "$@" "$f"; fi; done; sed -ri')
            expect(dockerfile).to include(%q(MaxAuthTries 1000/' "$@"))
          end
        end

        it 'uses zypper on sles' do
          FakeFS.deactivate!
          dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                'platform' => Beaker::Platform.new('sles-12-x86_64'),
                                                                'image' => 'foobar',
                                                              }))

          expect(dockerfile).to include('zypper -n in openssh')
        end

        it 'copies the vendor sshd_config before editing it on sles' do
          FakeFS.deactivate!
          dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                'platform' => Beaker::Platform.new('sles-16-x86_64'),
                                                                'image' => 'foobar',
                                                              }))

          fix = 'if [ ! -e /etc/ssh/sshd_config ]; then cp /usr/etc/ssh/sshd_config /etc/ssh/sshd_config; fi'
          expect(dockerfile.index(fix)).to be < dockerfile.index('sed -ri')
        end

        it 'tolerates an empty /etc/pam.d on sles' do
          FakeFS.deactivate!
          dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                'platform' => Beaker::Platform.new('sles-16-x86_64'),
                                                                'image' => 'foobar',
                                                              }))

          expect(dockerfile).to include('for f in /etc/pam.d/*; do if [ -f "$f" ]; then sed')
          expect(dockerfile).not_to include('-i /etc/pam.d/*')
        end

        it 'starts sshd directly by default on sles' do
          FakeFS.deactivate!
          dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                'platform' => Beaker::Platform.new('sles-16-x86_64'),
                                                                'image' => 'foobar',
                                                              }))

          expect(dockerfile).to include('CMD ["sh", "-c", "/usr/sbin/sshd; tail -f /dev/null"]')
        end

        it 'uses pacman on archlinux' do
          FakeFS.deactivate!
          dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                'platform' => Beaker::Platform.new('archlinux-current-x86_64'),
                                                                'image' => 'foobar',
                                                              }))

          expect(dockerfile).to include('pacman --sync --refresh --noconfirm archlinux-keyring')
          expect(dockerfile).to include('pacman --sync --refresh --noconfirm --sysupgrade')
          expect(dockerfile).to include('pacman --sync --noconfirm curl net-tools openssh')
        end
      end

      describe '#install_and_run_ssh' do
        let(:test_container) { object_double(container) }
        let(:host) { hosts[0] }

        before do
          host[:docker_container] = test_container
        end

        it 'restarts sshd without systemd on sles' do
          host['platform'] = Beaker::Platform.new('sles-16-x86_64')
          docker.install_and_run_ssh(host)

          expect(test_container).to receive(:exec).with(['/bin/sh', '-c', 'kill -HUP "$(cat /run/sshd.pid 2>/dev/null)" 2>/dev/null || /usr/sbin/sshd'])
          host.ssh_service_restart
        end

        it 'prefers signalling init when docker_cmd runs sshd on sles' do
          host['platform'] = Beaker::Platform.new('sles-16-x86_64')
          host[:docker_cmd] = ['/usr/sbin/sshd', '-D']
          docker.install_and_run_ssh(host)

          expect(test_container).to receive(:exec).with(%w[kill -1 1])
          host.ssh_service_restart
        end
      end

      describe '#fix_ssh' do
        let(:test_container) { object_double(container) }
        let(:host) { hosts[0] }

        before do
          allow(test_container).to receive(:id).and_return('abcdef')
        end

        it 'runs the Dockerfile sshd configuration step when called without a host' do
          FakeFS.deactivate!
          dockerfile = docker.send(:dockerfile_for, make_host('none', {
                                                                'platform' => 'centos-7-x86_64',
                                                                'image' => 'foobar',
                                                              }))
          step = dockerfile.lines.find { |line| line.start_with?('RUN set -- /etc/ssh/sshd_config;') }
          expect(test_container).to receive(:exec).once.with(['/bin/sh', '-c', step.delete_prefix('RUN ').chomp])
          docker.send(:fix_ssh, test_container)
        end

        it 'execs sshd on alpine' do
          host['platform'] = Beaker::Platform.new('alpine-3.8-x86_64')
          expect(test_container).to receive(:exec).with(['/bin/sh', '-c', docker.send(:sshd_config_command)])
          expect(test_container).to receive(:exec).with(%w[/usr/sbin/sshd])
          docker.send(:fix_ssh, test_container, host)
        end

        it 'restarts ssh service on ubuntu' do
          host['platform'] = Beaker::Platform.new('ubuntu-20.04-x86_64')
          expect(test_container).to receive(:exec).with(['/bin/sh', '-c', docker.send(:sshd_config_command)])
          expect(test_container).to receive(:exec).with(%w[service ssh restart])
          docker.send(:fix_ssh, test_container, host)
        end

        it 'restarts sshd without systemd on sles' do
          host['platform'] = Beaker::Platform.new('sles-16-x86_64')
          expect(test_container).to receive(:exec).with(['/bin/sh', '-c', docker.send(:sshd_config_command)])
          expect(test_container).to receive(:exec).with(['/bin/sh', '-c', 'kill -HUP "$(cat /run/sshd.pid 2>/dev/null)" 2>/dev/null || /usr/sbin/sshd'])
          docker.send(:fix_ssh, test_container, host)
        end

        it 'restarts sshd service otherwise' do
          host['platform'] = Beaker::Platform.new('centos-6-x86_64')
          expect(test_container).to receive(:exec).with(['/bin/sh', '-c', docker.send(:sshd_config_command)])
          expect(test_container).to receive(:exec).with(%w[service sshd restart])
          docker.send(:fix_ssh, test_container, host)
        end
      end
    end
  end
end

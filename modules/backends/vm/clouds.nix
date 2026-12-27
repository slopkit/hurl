# Files that start a VM from a cloud's console and run the install script on
# its first boot through cloud-init.
{
  lib,
  spec,
  installer,
}:

let
  inherit (lib) concatMapStrings optionalAttrs;

  asked = lib.filterAttrs (_: s: s.from == "ask") spec.secrets;
  askedNames = lib.attrNames asked;

  indent =
    text:
    concatMapStrings (line: if line == "" then "\n" else "      ${line}\n") (
      lib.splitString "\n" (lib.removeSuffix "\n" text)
    );

  # `value` maps "SLOPKIT_HOST" or a secret's name to what goes in the file.
  answerFile =
    {
      name,
      path,
      comment,
      encoding ? null,
      value,
    }:
    ''
      ${comment}  - path: ${path}
          permissions: '0600'
      ${lib.optionalString (encoding != null) "    encoding: ${encoding}\n"}    content: "${value name}"
    '';

  cloudConfig =
    {
      header ? "",
      hostComment ? "",
      comments ? false,
      encoding ? null,
      value,
    }:
    ''
      #cloud-config
      ${header}write_files:
      ${
        answerFile {
          name = "SLOPKIT_HOST";
          path = "/etc/slopkit/host";
          comment = hostComment;
          inherit encoding value;
        }
      }${
        concatMapStrings (
          name:
          answerFile {
            inherit name encoding value;
            path = "/etc/slopkit/secrets/${name}";
            comment = lib.optionalString comments "  # ${asked.${name}.description}${
                lib.optionalString asked.${name}.optional " (optional)"
              }.\n";
          }
        ) askedNames
      }  - path: /usr/local/sbin/slopkit-install
          permissions: '0755'
          content: |
      ${indent installer}runcmd:
        - [/usr/local/sbin/slopkit-install]
    '';

  pasteable = cloudConfig {
    header = ''
      # ${spec.title} on one Ubuntu 24.04 x86_64 VM. Paste this file as the VM's
      # user data (cloud-init) and open ports 80 and 443.
    '';
    hostComment = "  # A domain that points at the VM. Empty: the VM's public IPv4.\n";
    comments = true;
    value = _: "";
  };

  # Templates put parameters into the user data: cut it at the markers.
  marker = name: "@@parameter:${name}@@";
  templated = cloudConfig {
    encoding = "b64";
    value = marker;
  };
  cut =
    render:
    lib.filter (p: p != "") (
      map (p: if lib.isList p then render (lib.head p) else p) (
        builtins.split "@@parameter:([A-Za-z0-9_]+)@@" templated
      )
    );

  # Parameter names are letters and digits only on CloudFormation.
  camel =
    name:
    concatMapStrings (w: lib.toUpper (lib.substring 0 1 w) + lib.toLower (lib.substring 1 (-1) w)) (
      lib.splitString "_" name
    );
  lowerFirst = s: lib.toLower (lib.substring 0 1 s) + lib.substring 1 (-1) s;

  size =
    {
      "2" = {
        aws = "t3.small";
        azure = "Standard_B2als_v2";
        gcp = "e2-small";
      };
      "4" = {
        aws = "t3.medium";
        azure = "Standard_B2als_v2";
        gcp = "e2-medium";
      };
      "8" = {
        aws = "t3.large";
        azure = "Standard_B2as_v2";
        gcp = "e2-standard-2";
      };
    }
    .${toString spec.memoryGb};

  domainHelp = "Optional domain that will point at this VM. Empty uses its public IP address.";

  tagged = [
    {
      Key = "Name";
      Value = {
        Ref = "AWS::StackName";
      };
    }
  ];

  # Its own VPC, so it works in accounts without a default one and deleting the
  # stack removes everything. The address is bound to the network interface
  # before the VM boots: attaching it later would cut the installer's downloads.
  aws = {
    AWSTemplateFormatVersion = "2010-09-09";
    Description = "${spec.title} on one Ubuntu VM";
    Parameters = {
      Domain = {
        Type = "String";
        Default = "";
        Description = domainHelp;
      };
      InstanceType = {
        Type = "String";
        Default = size.aws;
        Description = "x86_64 instance type";
      };
      DiskGb = {
        Type = "Number";
        Default = spec.diskGb;
        MinValue = 10;
        Description = "Disk size in GB";
      };
      SshFrom = {
        Type = "String";
        Default = "0.0.0.0/0";
        Description = "Addresses allowed to open SSH, which EC2 Instance Connect needs. Only keys log in.";
      };
      UbuntuImage = {
        Type = "AWS::SSM::Parameter::Value<AWS::EC2::Image::Id>";
        Default = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id";
        Description = "Leave as it is";
      };
    }
    // lib.mapAttrs' (
      name: s:
      lib.nameValuePair (camel name) (
        {
          Type = "String";
          NoEcho = true;
          Description = s.description;
        }
        // (if s.optional then { Default = ""; } else { MinLength = 1; })
      )
    ) asked;
    Conditions.NoDomain = {
      "Fn::Equals" = [
        { Ref = "Domain"; }
        ""
      ];
    };
    Resources = {
      Vpc = {
        Type = "AWS::EC2::VPC";
        Properties = {
          CidrBlock = "10.90.0.0/24";
          Tags = tagged;
        };
      };
      Gateway = {
        Type = "AWS::EC2::InternetGateway";
        Properties.Tags = tagged;
      };
      GatewayAttachment = {
        Type = "AWS::EC2::VPCGatewayAttachment";
        Properties = {
          VpcId = {
            Ref = "Vpc";
          };
          InternetGatewayId = {
            Ref = "Gateway";
          };
        };
      };
      Subnet = {
        Type = "AWS::EC2::Subnet";
        Properties = {
          VpcId = {
            Ref = "Vpc";
          };
          CidrBlock = "10.90.0.0/24";
          Tags = tagged;
        };
      };
      Routes = {
        Type = "AWS::EC2::RouteTable";
        Properties = {
          VpcId = {
            Ref = "Vpc";
          };
          Tags = tagged;
        };
      };
      DefaultRoute = {
        Type = "AWS::EC2::Route";
        DependsOn = "GatewayAttachment";
        Properties = {
          RouteTableId = {
            Ref = "Routes";
          };
          DestinationCidrBlock = "0.0.0.0/0";
          GatewayId = {
            Ref = "Gateway";
          };
        };
      };
      SubnetRoutes = {
        Type = "AWS::EC2::SubnetRouteTableAssociation";
        Properties = {
          SubnetId = {
            Ref = "Subnet";
          };
          RouteTableId = {
            Ref = "Routes";
          };
        };
      };
      Firewall = {
        Type = "AWS::EC2::SecurityGroup";
        Properties = {
          GroupDescription = "HTTP, HTTPS and SSH";
          VpcId = {
            Ref = "Vpc";
          };
          SecurityGroupIngress =
            map
              (port: {
                IpProtocol = "tcp";
                FromPort = port;
                ToPort = port;
                CidrIp = if port == 22 then { Ref = "SshFrom"; } else "0.0.0.0/0";
              })
              [
                80
                443
                22
              ];
          Tags = tagged;
        };
      };
      Interface = {
        Type = "AWS::EC2::NetworkInterface";
        Properties = {
          SubnetId = {
            Ref = "Subnet";
          };
          GroupSet = [ { Ref = "Firewall"; } ];
          Tags = tagged;
        };
      };
      Address = {
        Type = "AWS::EC2::EIP";
        DependsOn = "GatewayAttachment";
        Properties = {
          Domain = "vpc";
          Tags = tagged;
        };
      };
      AddressOnInterface = {
        Type = "AWS::EC2::EIPAssociation";
        Properties = {
          AllocationId = {
            "Fn::GetAtt" = [
              "Address"
              "AllocationId"
            ];
          };
          NetworkInterfaceId = {
            Ref = "Interface";
          };
        };
      };
      Vm = {
        Type = "AWS::EC2::Instance";
        DependsOn = [
          "AddressOnInterface"
          "DefaultRoute"
          "SubnetRoutes"
        ];
        Properties = {
          ImageId = {
            Ref = "UbuntuImage";
          };
          InstanceType = {
            Ref = "InstanceType";
          };
          NetworkInterfaces = [
            {
              DeviceIndex = "0";
              NetworkInterfaceId = {
                Ref = "Interface";
              };
            }
          ];
          BlockDeviceMappings = [
            {
              DeviceName = "/dev/sda1";
              Ebs = {
                VolumeSize = {
                  Ref = "DiskGb";
                };
                VolumeType = "gp3";
                Encrypted = true;
              };
            }
          ];
          MetadataOptions = {
            HttpTokens = "required";
            HttpPutResponseHopLimit = 1;
          };
          UserData = {
            "Fn::Base64"."Fn::Join" = [
              ""
              (cut (name: {
                "Fn::Base64" =
                  if name == "SLOPKIT_HOST" then
                    {
                      "Fn::If" = [
                        "NoDomain"
                        { Ref = "Address"; }
                        { Ref = "Domain"; }
                      ];
                    }
                  else
                    { Ref = camel name; };
              }))
            ];
          };
          Tags = tagged;
        };
      };
    };
    Outputs = {
      Url = {
        Description = "Ready about 3 minutes after the stack is created";
        Value."Fn::Join" = [
          ""
          [
            "https://"
            {
              "Fn::If" = [
                "NoDomain"
                { Ref = "Address"; }
                { Ref = "Domain"; }
              ];
            }
          ]
        ];
      };
      PublicIp = {
        Description = "Point your domain here";
        Value = {
          Ref = "Address";
        };
      };
      Shell = {
        Description = "Opens a shell in the browser; it prints the next steps";
        Value."Fn::Sub" =
          "https://\${AWS::Region}.console.aws.amazon.com/ec2-instance-connect/ssh?connType=standard&instanceId=\${Vm}&osUser=ubuntu&region=\${AWS::Region}";
      };
    };
  };

  armParameter = name: if name == "SLOPKIT_HOST" then "host" else lowerFirst (camel name);
  armLiterals = lib.filter lib.isString (
    cut (name: {
      inherit name;
    })
  );
  armUserData =
    let
      go =
        parts: i:
        if parts == [ ] then
          [ ]
        else
          let
            p = lib.head parts;
            rest = lib.tail parts;
          in
          if lib.isString p then
            [ "variables('userData${toString i}')" ] ++ go rest (i + 1)
          else
            [
              (
                if p.name == "SLOPKIT_HOST" then
                  "base64(if(empty(parameters('domain')), reference('${spec.name}-ip').ipAddress, parameters('domain')))"
                else
                  "base64(parameters('${armParameter p.name}'))"
              )
            ]
            ++ go rest i;
    in
    "[base64(concat(${
      lib.concatStringsSep ", " (
        go (cut (name: {
          inherit name;
        })) 0
      )
    }))]";

  # A leading "[" would make ARM read a literal as an expression.
  armLiteral = s: if lib.hasPrefix "[" s then "[${s}" else s;

  azure =
    let
      id = type: name: "[resourceId('Microsoft.Network/${type}', '${spec.name}-${name}')]";
      location = "[parameters('location')]";
      rule = priority: name: port: {
        inherit name;
        properties = {
          inherit priority;
          direction = "Inbound";
          access = "Allow";
          protocol = "Tcp";
          sourceAddressPrefix = "*";
          sourcePortRange = "*";
          destinationAddressPrefix = "*";
          destinationPortRange = port;
        };
      };
      network =
        type: name: extra:
        {
          inherit type location;
          apiVersion = "2024-05-01";
          name = "${spec.name}-${name}";
        }
        // extra;
    in
    {
      "$schema" = "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#";
      contentVersion = "1.0.0.0";
      parameters = {
        location = {
          type = "string";
          defaultValue = "[resourceGroup().location]";
          metadata.description = "Region of every resource";
        };
        sshPublicKey = {
          type = "string";
          metadata.description = "Your SSH public key: logs in as azureuser";
        };
        domain = {
          type = "string";
          defaultValue = "";
          metadata.description = domainHelp;
        };
        vmSize = {
          type = "string";
          defaultValue = size.azure;
          metadata.description = "x86_64 VM size";
        };
        diskGb = {
          type = "int";
          defaultValue = spec.diskGb;
          minValue = 30;
          metadata.description = "Disk size in GB";
        };
      }
      // lib.mapAttrs' (
        name: s:
        lib.nameValuePair (armParameter name) (
          {
            type = "securestring";
            metadata.description = s.description;
          }
          // (if s.optional then { defaultValue = ""; } else { minLength = 1; })
        )
      ) asked;
      variables = lib.listToAttrs (
        lib.imap0 (i: s: lib.nameValuePair "userData${toString i}" (armLiteral s)) armLiterals
      );
      resources = [
        (network "Microsoft.Network/networkSecurityGroups" "firewall" {
          properties.securityRules = [
            (rule 100 "http" "80")
            (rule 110 "https" "443")
            (rule 120 "ssh" "22")
          ];
        })
        (network "Microsoft.Network/publicIPAddresses" "ip" {
          sku.name = "Standard";
          properties.publicIPAllocationMethod = "Static";
        })
        (network "Microsoft.Network/virtualNetworks" "network" {
          dependsOn = [ (id "networkSecurityGroups" "firewall") ];
          properties = {
            addressSpace.addressPrefixes = [ "10.90.0.0/24" ];
            subnets = [
              {
                name = "default";
                properties = {
                  addressPrefix = "10.90.0.0/24";
                  networkSecurityGroup.id = id "networkSecurityGroups" "firewall";
                };
              }
            ];
          };
        })
        (network "Microsoft.Network/networkInterfaces" "interface" {
          dependsOn = [
            (id "virtualNetworks" "network")
            (id "publicIPAddresses" "ip")
          ];
          properties.ipConfigurations = [
            {
              name = "default";
              properties = {
                subnet.id = "[resourceId('Microsoft.Network/virtualNetworks/subnets', '${spec.name}-network', 'default')]";
                publicIPAddress.id = id "publicIPAddresses" "ip";
              };
            }
          ];
        })
        {
          type = "Microsoft.Compute/virtualMachines";
          apiVersion = "2024-07-01";
          inherit (spec) name;
          inherit location;
          dependsOn = [ (id "networkInterfaces" "interface") ];
          properties = {
            hardwareProfile.vmSize = "[parameters('vmSize')]";
            storageProfile = {
              imageReference = {
                publisher = "Canonical";
                offer = "ubuntu-24_04-lts";
                sku = "server";
                version = "latest";
              };
              osDisk = {
                createOption = "FromImage";
                diskSizeGB = "[parameters('diskGb')]";
                managedDisk.storageAccountType = "StandardSSD_LRS";
              };
            };
            osProfile = {
              computerName = spec.name;
              adminUsername = "azureuser";
              customData = armUserData;
              linuxConfiguration = {
                disablePasswordAuthentication = true;
                ssh.publicKeys = [
                  {
                    path = "/home/azureuser/.ssh/authorized_keys";
                    keyData = "[parameters('sshPublicKey')]";
                  }
                ];
              };
            };
            networkProfile.networkInterfaces = [ { id = id "networkInterfaces" "interface"; } ];
          };
        }
      ];
      outputs = {
        url = {
          type = "string";
          value = "[format('https://{0}', if(empty(parameters('domain')), reference('${spec.name}-ip').ipAddress, parameters('domain')))]";
        };
        publicIp = {
          type = "string";
          value = "[reference('${spec.name}-ip').ipAddress]";
        };
      };
    };

  linode = ''
    #!/bin/bash
    # ${spec.title} on Ubuntu 24.04. Use it as a StackScript.
    # <UDF name="domain" label="Domain that points at this Linode (empty: its IP address)" default="" />
    ${
      concatMapStrings (
        name:
        let
          s = asked.${name};
        in
        "# <UDF name=\"${lib.toLower name}\" label=\"${s.description}\"${lib.optionalString s.optional " default=\"\""} />\n"
      ) askedNames
    }set -euo pipefail
    cat >/usr/local/sbin/slopkit-install <<'SLOPKIT_INSTALL_EOF'
    ${installer}SLOPKIT_INSTALL_EOF
    chmod 0755 /usr/local/sbin/slopkit-install
    export SLOPKIT_HOST="$DOMAIN"
    ${
      concatMapStrings (name: "export ${name}=\"$" + lib.toUpper name + "\"\n") askedNames
    }/usr/local/sbin/slopkit-install
  '';

  gcp = ''
    #!/usr/bin/env bash
    # Creates a Google Cloud VM running ${spec.title}. Run it in Cloud Shell.
    # Optional environment: ZONE, MACHINE_TYPE, DISK_GB, SLOPKIT_HOST${
      concatMapStrings (n: ", ${n}") askedNames
    }
    set -euo pipefail

    zone=''${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}
    if [ -z "$zone" ]; then zone=us-central1-a; fi
    ${concatMapStrings (
      name:
      let
        s = asked.${name};
      in
      ''
        if [ -z "''${${name}+x}" ]; then
          read -rsp ${lib.escapeShellArg "${s.description}: "} ${name} </dev/tty; echo
        fi
      ''
    ) askedNames}
    b64() { printf '%s' "$1" | base64 -w0; }
    user_data=$(mktemp)
    trap 'rm -f "$user_data"' EXIT
    {
    ${
      lib.concatStrings (
        cut' (name: "printf %s \"$(b64 \"\${${name}:-}\")\"\n") (
          s: "cat <<'SLOPKIT_GCP_EOF' | head -c -1\n${s}\nSLOPKIT_GCP_EOF\n"
        )
      )
    }} >"$user_data"

    if ! gcloud compute firewall-rules describe slopkit-web >/dev/null 2>&1; then
      gcloud compute firewall-rules create slopkit-web \
        --allow=tcp:80,tcp:443 --target-tags=slopkit-web
    fi
    gcloud compute instances create ${spec.name} \
      --zone="$zone" \
      --machine-type="''${MACHINE_TYPE:-${size.gcp}}" \
      --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
      --boot-disk-size="''${DISK_GB:-${toString spec.diskGb}}GB" \
      --tags=slopkit-web \
      --metadata-from-file=user-data="$user_data"
    ip=$(gcloud compute instances describe ${spec.name} --zone="$zone" \
      --format='value(networkInterfaces[0].accessConfigs[0].natIP)')
    echo "Ready in about 3 minutes: https://''${SLOPKIT_HOST:-$ip}"
    echo "Next steps: gcloud compute ssh ${spec.name} --zone=$zone"
  '';

  cut' =
    render: literal:
    map (p: if lib.isString p then literal p else render p.name) (
      cut (name: {
        inherit name;
      })
    );

  url = file: "${spec.baseUrl}/${file}";
  links =
    optionalAttrs (spec.baseUrl != null) {
      azure = "https://portal.azure.com/#create/Microsoft.Template/uri/${lib.escapeURL (url "azure.json")}";
      gcpScript = url "gcp.sh";
      cloudInit = url "cloud-init.yaml";
      installer = url "install.sh";
    }
    // optionalAttrs (spec.awsTemplateUrl != null) {
      aws = "https://console.aws.amazon.com/cloudformation/home#/stacks/create/review?templateURL=${lib.escapeURL spec.awsTemplateUrl}&stackName=${spec.name}";
    }
    // optionalAttrs (spec.linodeStackScriptId != null) {
      linode = "https://cloud.linode.com/linodes/create/stackscripts?stackScriptID=${toString spec.linodeStackScriptId}";
    };

  # AWS takes 16 KB of user data, less what the base64 of the answers adds.
  limit = 15000;
  length = builtins.stringLength templated;
in
if length > limit then
  throw "VM backend, app '${spec.name}': the user data is ${toString length} bytes and AWS takes ${toString limit}; shorten app.vm.setup"
else
  {
    "cloud-init.yaml" = pasteable;
    "aws.json" = builtins.toJSON aws + "\n";
    "azure.json" = builtins.toJSON azure + "\n";
    "linode.sh" = linode;
    "gcp.sh" = gcp;
    "links.json" = builtins.toJSON links + "\n";
  }

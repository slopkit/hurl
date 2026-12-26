Feature: deploy.nix schema lock

  Scenario: A deploy.nix that sets top-level cluster objects is refused
    When Push evaluates the deploy.nix "test/fixtures/reject-top-level-kubernetes.nix"
    Then evaluation fails naming "top-level attribute 'kubernetes' is not allowed"
    And the error names the deploy.nix

  Scenario: Top-level cluster objects do not reach manifest generation
    When Push generates manifests for the deploy.nix "test/fixtures/reject-top-level-kubernetes.nix"
    Then evaluation fails naming "top-level attribute 'kubernetes' is not allowed"
    And the error names the deploy.nix

  Scenario: A deploy.nix that imports another module is refused
    When Push evaluates the deploy.nix "test/fixtures/reject-top-level-imports.nix"
    Then evaluation fails naming "top-level attribute 'imports' is not allowed"
    And the error names the deploy.nix

  Scenario: A deploy.nix targeting a system namespace is refused
    When Push evaluates the deploy.nix "test/fixtures/reject-app-name-reserved-kube-system.nix"
    Then evaluation fails naming "app.name 'kube-system' is a reserved system namespace"
    And the error names the deploy.nix

  Scenario: A merge-wrapped app name is refused
    When Push evaluates the deploy.nix "test/fixtures/reject-app-name-mkforce.nix"
    Then evaluation fails naming "app.name must be a plain string"
    And the error names the deploy.nix

  Scenario: A valid deploy.nix still evaluates
    When Push evaluates the deploy.nix "test/fixtures/static-deploy.nix"
    Then the app is named "static"

  Scenario: A valid function deploy.nix still evaluates
    When Push evaluates the deploy.nix "apps/example-web/deploy.nix"
    Then the app is named "example-web"

  Scenario: A function deploy.nix receives its variables
    When Push evaluates the deploy.nix "test/fixtures/good-deploy.nix" with "MY_SECRET" set to "from-env"
    Then the app is named "good"
    And the app environment has "SECRET" set to "from-env"

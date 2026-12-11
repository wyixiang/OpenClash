require 'yaml'

path, group_name, auto_name, recovery_name = ARGV
content = YAML.load_file(path, aliases: true)
groups = content.fetch('proxy-groups')
primary = groups.find { |group| group['name'] == group_name }
automatic = groups.find { |group| group['name'] == auto_name }
abort 'Configured selector or automatic group is missing' unless
  primary && primary['type'] == 'select' && automatic &&
  %w[url-test fallback].include?(automatic['type'])
abort 'The selector must already offer the automatic group' unless Array(primary['proxies']).include?(auto_name)

# Inherit the original automatic group's candidates and subscription filters.
keys = %w[proxies use include-all include-all-proxies include-all-providers filter exclude-filter exclude-type]
recovery = Marshal.load(Marshal.dump(automatic.select { |key, _value| keys.include?(key) }))
recovery['name'] = recovery_name
recovery['type'] = 'select'
existing = groups.index { |group| group['name'] == recovery_name }
if existing
  groups[existing] = recovery
else
  groups << recovery
end
primary['proxies'] = Array(primary['proxies']) | [recovery_name]
File.write(path, YAML.dump(content))

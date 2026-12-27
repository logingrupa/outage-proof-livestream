# DashboardUx.Tests.ps1
# Text checks on dashboard/: ids that app.js needs, load order, escaping, no outside
# requests, accessibility hooks and unused styles. What the page SAYS is tested in
# dashboard-format.test.js; how it looks is checked by eye.

BeforeAll {
    $dashboardRoot = Join-Path $PSScriptRoot '../dashboard'
    $script:Html = Get-Content -LiteralPath (Join-Path $dashboardRoot 'index.html') -Raw
    $script:AppJs = Get-Content -LiteralPath (Join-Path $dashboardRoot 'app.js') -Raw
    $script:FormatJs = Get-Content -LiteralPath (Join-Path $dashboardRoot 'format.js') -Raw
    $script:Css = Get-Content -LiteralPath (Join-Path $dashboardRoot 'app.css') -Raw
}

Describe 'Dashboard page' -Tag 'Quick' {

    Context 'wiring' {

        It 'has every id that app.js looks up by name' {
            $ids = [regex]::Matches($script:AppJs, '(?:byId|showMessage|renderTapePart)\("([\w-]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
            $ids.Count | Should -BeGreaterThan 30
            foreach ($id in $ids) { $script:Html | Should -Match "id=`"$id`"" }
        }

        It 'uses every id only once' {
            $ids = [regex]::Matches($script:Html, '\bid="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
            $ids | Group-Object | Where-Object Count -gt 1 | Should -BeNullOrEmpty
        }

        It 'has a field for every setting and a line for every fact' {
            $settings = [regex]::Matches($script:AppJs, '(?m)^    ([A-Z_]+): "') | ForEach-Object { "setting-$($_.Groups[1].Value)" }
            $settings.Count | Should -Be 6
            $facts = 'state', 'file', 'bytes', 'ack', 'network-card', 'reconnects', 'cause', 'uptime' | ForEach-Object { "fact-$_" }
            foreach ($id in @($settings) + $facts) { $script:Html | Should -Match "id=`"$id`"" }
        }

        It 'offers only settings that Config.psm1 knows, or every Save would be refused' {
            $schema = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../lib/Config.psm1') -Raw
            foreach ($match in [regex]::Matches($script:AppJs, '(?m)^    ([A-Z_]+): "(\w+)"')) {
                $schema | Should -Match "EnvKey = '$($match.Groups[1].Value)';\s+Property = '$($match.Groups[2].Value)'"
            }
        }

        It 'has the four buttons in the planned order, all disabled until the server has answered' {
            $buttons = [regex]::Matches($script:Html, '<button[^>]*data-action="([\w-]+)"[^>]*>')
            $buttons | ForEach-Object { $_.Groups[1].Value } | Should -Be @('start', 'finish', 'skip', 'stop-now')
            $buttons | ForEach-Object { $_.Value | Should -Match '\bdisabled\b' }
        }

        It 'loads format.js before app.js' {
            $script:Html.IndexOf('src="format.js"') | Should -BeGreaterThan -1
            $script:Html.IndexOf('src="format.js"') | Should -BeLessThan $script:Html.IndexOf('src="app.js"')
        }

        It 'uses the control, config, recordings and reconnect endpoints' {
            foreach ($url in '/api/stats', '/api/control', '/api/config', '/api/recordings', '/api/recordings/delete', '/api/youtube-reconnect') {
                $script:AppJs | Should -Match ([regex]::Escape("`"$url`""))
            }
        }
    }

    Context 'safety' {

        It 'never builds markup from data' {
            $script:AppJs | Should -Not -Match 'innerHTML|outerHTML|insertAdjacentHTML|document\.write'
        }

        It 'requests nothing from outside this machine' {
            $withoutSvgNamespace = $script:AppJs -replace [regex]::Escape('http://www.w3.org/2000/svg'), ''
            foreach ($text in $script:Html, $script:Css, $script:FormatJs, $withoutSvgNamespace) {
                $text | Should -Not -Match '(?i)https?://|@import|src="//'
            }
        }

        It 'removes green everywhere when the VPS has not confirmed' {
            $script:Css | Should -Match 'main\[data-confirmed="no"\]\s*\{\s*--safe:\s*var\(--soft\)'
            $script:Html | Should -Match '<main[^>]*data-confirmed="no"'
            ([regex]::Matches($script:Css, '#6fd6c3')).Count | Should -Be 1 -Because 'a second literal would escape that rule'
        }
    }

    Context 'accessibility' {

        It 'announces the title, not the counting detail line' {
            $script:Html | Should -Match '<p id="announcement"[^>]*role="status"'
            $script:Html | Should -Match '<p id="headline-detail"></p>'
        }

        It 'shows keyboard focus and respects reduced motion' {
            $script:Css | Should -Match ':focus-visible\s*\{\s*outline:'
            $script:Css | Should -Match 'prefers-reduced-motion: reduce'
        }

        It 'labels every settings field' {
            $fields = [regex]::Matches($script:Html, '<(?:input|select)[^>]*\bid="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
            foreach ($id in $fields) { $script:Html | Should -Match "<label for=`"$id`"" }
        }
    }

    Context 'nothing left over' {

        It 'styles no class that the page does not use' {
            $classes = [regex]::Matches($script:Css, '\.([a-z][\w-]*)(?=[\s,.:>{\[])') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
            foreach ($class in $classes) {
                ($script:Html + $script:AppJs + $script:FormatJs) | Should -Match "\b$class\b"
            }
        }

        It 'exports nothing from format.js that only tests use' {
            $exports = [regex]::Match($script:FormatJs, 'const DashboardFormat = \{([^}]*)\}').Groups[1].Value -split '[,\s]+' | Where-Object { $_ }
            $testedInternally = @('resolveDeliveryState')
            foreach ($name in $exports | Where-Object { $_ -notin $testedInternally }) { $script:AppJs | Should -Match "Format\.$name\b" }
        }

        It 'has no trace of the video editor, which is a later phase' {
            ($script:Html + $script:AppJs) | Should -Not -Match '(?i)cut or end video|filmstrip|role="tab"'
        }
    }
}

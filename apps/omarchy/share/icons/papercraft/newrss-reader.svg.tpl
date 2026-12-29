<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 512 512">
  <title>NewRSS</title>
  <desc>A feed mark in the theme's colors: two waves in the main color around a dot in the mark color, with a hard shadow.</desc>
  <defs>
    <linearGradient id="main" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="24" y2="24">
      <stop stop-color="{{ icon_main }}"/>
      <stop offset="1" stop-color="{{ icon_main_end }}"/>
    </linearGradient>
  </defs>
  <g transform="translate(256 256) scale(1.2) translate(-256 -256)">
    <!-- The mark, on a 24 unit square. -->
    <g transform="translate(88 88) scale(14)" fill="none" stroke-width="4.4" stroke-linecap="round">
      <!-- Its silhouette, as one hard shadow. -->
      <g transform="translate(0 .6)" stroke="{{ icon_shadow }}">
        <path d="M4.4 2.2a17.4 17.4 0 0 1 17.4 17.4"/>
        <path d="M4.4 10.2a9.4 9.4 0 0 1 9.4 9.4"/>
        <circle cx="4.4" cy="19.6" r="3.6" fill="{{ icon_shadow }}" stroke="none"/>
      </g>
      <path d="M4.4 2.2a17.4 17.4 0 0 1 17.4 17.4" stroke="url(#main)"/>
      <path d="M4.4 10.2a9.4 9.4 0 0 1 9.4 9.4" stroke="url(#main)"/>
      <circle cx="4.4" cy="19.6" r="3.6" fill="{{ icon_mark }}"/>
    </g>
  </g>
</svg>
